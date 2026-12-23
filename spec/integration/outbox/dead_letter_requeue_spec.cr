require "../../spec_helper"
require "../../support/db/test_database"
require "../../support/event_helpers"

private def requeue_repository
  KemalcrStarter::Infrastructure::DB::OutboxEventRepository.new(TestDatabase.database)
end

private def seed_requeue_event
  event = TestOrganizationCreated.new("org_requeue", "Original", "usr_requeue", "correlation_requeue", "causation_requeue")
  requeue_repository.create(event)
  TestDatabase.database.exec "UPDATE outbox_events SET attempts = 3, max_retries = 7, last_error = 'failure', polled_at = NOW() - INTERVAL '1 hour' WHERE id = $1", event.event_id
  requeue_repository.move_to_dead_letter(event.event_id, "failure")
  {event, requeue_repository.list_dead_letters.first.id}
end

private def requeue_dead_count : Int64
  TestDatabase.database.scalar("SELECT COUNT(*) FROM dead_letter_events").as(Int64)
end

private def concurrent_requeue(ids : Array(String)) : Array(Bool)
  start = Channel(Nil).new(ids.size)
  results = Channel(Bool | Exception).new(ids.size)
  ids.each do |id|
    spawn do
      start.receive
      begin
        results.send(requeue_repository.requeue_dead_letter(id))
      rescue ex
        results.send(ex)
      end
    end
  end
  ids.size.times { start.send(nil) }
  outcomes = [] of Bool
  ids.size.times do
    select
    when result = results.receive
      result.should be_a(Bool)
      outcomes << result.as(Bool)
    when timeout(5.seconds)
      raise "requeue worker did not finish"
    end
  end
  outcomes.sort_by { |value| value ? 1 : 0 }
end

describe "Dead-letter requeue identity" do
  before_each do
    TestDatabase.migrate!
    TestDatabase.truncate_all!
  end

  after_each do
    TestDatabase.database.exec "ALTER TABLE outbox_events DROP CONSTRAINT IF EXISTS spec_reject_requeue"
    TestDatabase.database.exec "DROP TRIGGER IF EXISTS spec_reject_dead_delete ON dead_letter_events"
    TestDatabase.database.exec "DROP FUNCTION IF EXISTS spec_reject_dead_delete()"
  end

  it "reactivates the original row and preserves its identity, payload, timestamps and policy" do
    event, dead_id = seed_requeue_event
    original = requeue_repository.find(event.event_id).not_nil!
    requeue_repository.requeue_dead_letter(dead_id).should be_true
    stored = requeue_repository.find(event.event_id).not_nil!
    stored.status.should eq "pending"
    stored.attempts.should eq 0
    stored.last_error.should be_nil
    stored.locked_at.should be_nil
    stored.max_retries.should eq 7
    stored.polled_at.should eq original.polled_at
    stored.created_at.should eq original.created_at
    stored.event_data.should eq original.event_data
    stored.aggregate_id.should eq "org_requeue"
    stored.correlation_id.should eq "correlation_requeue"
    stored.causation_id.should eq "causation_requeue"
    TestDatabase.database.scalar("SELECT COUNT(*) FROM outbox_events").as(Int64).should eq 1
    requeue_dead_count.should eq 0
  end

  it "restores a missing original using its original event ID" do
    event, dead_id = seed_requeue_event
    TestDatabase.database.exec "DELETE FROM outbox_events WHERE id = $1", event.event_id
    requeue_repository.requeue_dead_letter(dead_id).should be_true
    stored = requeue_repository.find(event.event_id)
    stored.should_not be_nil
    stored.not_nil!.status.should eq "pending"
    JSON.parse(stored.not_nil!.event_data)["name"].as_s.should eq "Original"
    stored.not_nil!.correlation_id.should eq "correlation_requeue"
    requeue_repository.find(dead_id).should be_nil
    requeue_dead_count.should eq 0
  end

  it "rejects unknown original identity without consuming the dead-letter record" do
    event, dead_id = seed_requeue_event
    TestDatabase.database.exec "UPDATE dead_letter_events SET original_event_id = NULL WHERE id = $1", dead_id
    requeue_repository.requeue_dead_letter(dead_id).should be_false
    requeue_repository.find(event.event_id).not_nil!.status.should eq "dead_letter"
    requeue_dead_count.should eq 1
  end

  {"pending", "in_progress", "dispatched"}.each do |status|
    it "does not replace an original already in #{status} state" do
      event, dead_id = seed_requeue_event
      TestDatabase.database.exec "UPDATE outbox_events SET status = $2 WHERE id = $1", event.event_id, status
      requeue_repository.requeue_dead_letter(dead_id).should be_false
      requeue_repository.find(event.event_id).not_nil!.status.should eq status
      TestDatabase.database.scalar("SELECT COUNT(*) FROM outbox_events").as(Int64).should eq 1
      requeue_dead_count.should eq 1
    end
  end

  it "returns false when the requested dead-letter record is missing" do
    requeue_repository.requeue_dead_letter("missing").should be_false
  end

  it "preserves the identity recognized by completed consumers when reclaimed" do
    event, dead_id = seed_requeue_event
    processed = KemalcrStarter::Infrastructure::DB::ProcessedEventRepository.new(TestDatabase.database)
    processed.mark_processed(event.event_id, "consumer:completed")
    requeue_repository.requeue_dead_letter(dead_id).should be_true
    claimed = requeue_repository.next_batch(1).first
    claimed.id.should eq event.event_id
    processed.already_processed?(claimed.id, "consumer:completed").should be_true
    TestDatabase.database.scalar("SELECT COUNT(*) FROM processed_events").as(Int64).should eq 1
  end

  it "allows one winner when two callers requeue the same dead-letter record" do
    event, dead_id = seed_requeue_event
    concurrent_requeue([dead_id, dead_id]).should eq [false, true]
    requeue_repository.find(event.event_id).not_nil!.status.should eq "pending"
    TestDatabase.database.scalar("SELECT COUNT(*) FROM outbox_events").as(Int64).should eq 1
    requeue_dead_count.should eq 0
  end

  {false, true}.each do |remove_original|
    it "allows one winner for distinct dead-letter records sharing #{remove_original ? "a missing" : "an existing"} original" do
      event, first_id = seed_requeue_event
      requeue_repository.move_to_dead_letter(event.event_id, "duplicate failure record")
      ids = requeue_repository.list_dead_letters.map(&.id)
      ids.size.should eq 2
      TestDatabase.database.exec "DELETE FROM outbox_events WHERE id = $1", event.event_id if remove_original
      concurrent_requeue(ids).should eq [false, true]
      requeue_repository.find(event.event_id).not_nil!.status.should eq "pending"
      TestDatabase.database.scalar("SELECT COUNT(*) FROM outbox_events").as(Int64).should eq 1
      requeue_dead_count.should eq 1
    end
  end

  it "rolls back reactivation when PostgreSQL rejects pending state" do
    event, dead_id = seed_requeue_event
    TestDatabase.database.exec "ALTER TABLE outbox_events ADD CONSTRAINT spec_reject_requeue CHECK (status != 'pending')"
    expect_raises(::PQ::PQError, /spec_reject_requeue/) { requeue_repository.requeue_dead_letter(dead_id) }
    requeue_repository.find(event.event_id).not_nil!.status.should eq "dead_letter"
    requeue_repository.find(event.event_id).not_nil!.attempts.should eq 3
    requeue_dead_count.should eq 1
  end

  it "rolls back the outbox change when deleting the dead-letter record fails" do
    event, dead_id = seed_requeue_event
    TestDatabase.database.exec <<-SQL
      CREATE FUNCTION spec_reject_dead_delete() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'spec_reject_dead_delete'; END;
      $$
    SQL
    TestDatabase.database.exec "CREATE TRIGGER spec_reject_dead_delete BEFORE DELETE ON dead_letter_events FOR EACH ROW EXECUTE FUNCTION spec_reject_dead_delete()"
    expect_raises(::PQ::PQError, /spec_reject_dead_delete/) { requeue_repository.requeue_dead_letter(dead_id) }
    stored = requeue_repository.find(event.event_id).not_nil!
    stored.status.should eq "dead_letter"
    stored.attempts.should eq 3
    TestDatabase.database.scalar("SELECT COUNT(*) FROM outbox_events").as(Int64).should eq 1
    requeue_dead_count.should eq 1
  end
end
