module KemalcrStarter
  module Infrastructure
    module DB
      # PostgreSQL reports constraint failures as PQ::PQError, which is not a ::DB::Error.
      module UniqueViolation
        SQLSTATE = "23505"

        def self.on?(error : ::PQ::PQError, constraint : String) : Bool
          error.field_message(:code) == SQLSTATE && error.field_message(:constraint_name) == constraint
        end
      end
    end
  end
end
