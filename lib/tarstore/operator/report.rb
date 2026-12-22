module TarStore

  #
  # What seal, prune, repack, snapshot and unpack (of a store) return: a Struct with events,
  # one for each directory (or file) in the order they were done, each with
  # path, action and detail. A failure is the action :fail.
  #
  module Report

    # true when nothing failed
    def ok?
      return events.none? { |event| event.action == :fail }
    end

    # how many events have the action
    def count (action)
      return events.count { |event| event.action == action }
    end

    # one directory (or file) done
    Event = Struct.new(:path, :action, :detail)

    # what seal, repack and unpack (of a store) return
    Result = Struct.new(:events, :dry_run) do
      include Report
    end

    #
    # The totals of the loose files that prune removed and kept, in a
    # result whose events include those of prune (Keeper::Pruned).
    #
    module Pruning

      # how many loose files were removed (or would be), in all
      def removed
        return events.select { |event| event.respond_to?(:removed) }.map { |event| event.removed }.sum
      end

      # how many were kept, in all
      def kept
        return events.select { |event| event.respond_to?(:kept) }.map { |event| event.kept.size }.sum
      end

    end

    # what seal and prune return: with removed and kept
    PruningResult = Struct.new(:events, :dry_run) do
      include Report
      include Report::Pruning
    end

  end

end
