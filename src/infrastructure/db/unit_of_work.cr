module KemalcrStarter
  module Infrastructure
    module DB
      module UnitOfWork
        # Joins the caller's transaction when a connection is given, otherwise opens one.
        def self.run(database : ::DB::Database, connection : ::DB::Connection?, & : ::DB::Connection -> T) : T forall T
          return yield connection if connection

          database.transaction { |txn| yield txn.connection }.as(T)
        end
      end
    end
  end
end
