# frozen_string_literal: true

module Jobs
  class RepairLibraryRosterPersonalEvents < ::Jobs::Onceoff
    def execute_onceoff(_args)
      LibraryRosterPersonalEvent.repair_existing!
    end
  end
end
