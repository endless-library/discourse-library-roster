# frozen_string_literal: true

class LibraryRosterAllocator
  Edge = Struct.new(:to, :capacity, :cost, :step, :reverse)

  def initialize
    @graph = []
  end

  def node
    @graph << []
    @graph.length - 1
  end

  def connect(from, to, capacity, cost, step = 0)
    forward = Edge.new(to, capacity, cost, step)
    backward = Edge.new(from, 0, step - cost, step, forward)
    forward.reverse = backward
    @graph[from] << forward
    @graph[to] << backward
    forward
  end

  # Reverse edges can move provisional assignments within the batch.
  def fill(source, sink)
    distance = Array.new(@graph.size, Float::INFINITY)
    previous = Array.new(@graph.size)
    queued = Array.new(@graph.size, false)
    distance[source] = 0
    queue = [source]
    cursor = 0
    while cursor < queue.size
      from = queue[cursor]
      cursor += 1
      queued[from] = false
      @graph[from].each do |edge|
        next if edge.capacity.zero?
        cost = distance[from] + edge.cost
        next unless cost < distance[edge.to]
        distance[edge.to] = cost
        previous[edge.to] = edge
        unless queued[edge.to] || edge.to == sink
          queue << edge.to
          queued[edge.to] = true
        end
      end
    end
    return false unless previous[sink]
    at = sink
    until at == source
      edge = previous.fetch(at)
      edge.capacity -= 1
      edge.reverse.capacity += 1
      edge.reverse.cost = -edge.cost
      edge.cost += edge.step
      at = edge.reverse.to
    end
    true
  end
end
