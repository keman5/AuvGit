import Foundation

/// A topologically ordered log retains unresolved parents as lanes at its lower frontier.
public struct CommitGraph: Sendable {
    public struct Segment: Hashable, Sendable {
        public let fromLane: Int
        public let toLane: Int
        public let fromY: Double
        public let toY: Double
        public let colorLane: Int
        public let lineageHash: String
        /// The child owning the edge; its publication state controls the stroke.
        public let sourceHash: String
    }
    public struct Row: Equatable, Sendable {
        public let hash: String
        public let nodeLane: Int
        public let laneCount: Int
        public let segments: [Segment]
    }
    public let rows: [Row]
    public let laneCount: Int
    public let frontier: [String]

    public init(commits: [GitCommit], firstParent: Bool = false) {
        var lanes: [String] = []
        var laneSources: [String: String] = [:]
        // Color identity is bound to the lineage when its lane is created,
        // not to the lane's shifting position after compaction.
        var laneColors: [String: Int] = [:]
        var nextColor = 0
        func color(for hash: String) -> Int {
            if let existing = laneColors[hash] { return existing }
            defer { nextColor += 1 }
            laneColors[hash] = nextColor
            return nextColor
        }
        var result: [Row] = []
        var maximum = 1
        for commit in commits {
            let topology = commit.graphParents ?? commit.parents
            var seenParents = Set<String>()
            let uniqueParents = topology.filter { $0 != commit.hash && seenParents.insert($0).inserted }
            let parents = firstParent ? Array(uniqueParents.prefix(1)) : uniqueParents
            let wasKnown = lanes.contains(commit.hash)
            if !wasKnown { lanes.append(commit.hash); _ = color(for: commit.hash) }
            let before = lanes
            let sources = laneSources
            let colors = laneColors
            let node = before.firstIndex(of: commit.hash)!
            lanes.remove(at: node)
            laneSources.removeValue(forKey: commit.hash)
            laneColors.removeValue(forKey: commit.hash)
            var insertion = min(node, lanes.count)
            for parent in parents where !lanes.contains(parent) {
                lanes.insert(parent, at: insertion)
                _ = color(for: parent)
                insertion += 1
            }
            // The most recent child to converge on a lane owns its stroke
            // below this row.
            for parent in parents { laneSources[parent] = commit.hash }
            var segments: [Segment] = []
            for (index, hash) in before.enumerated() {
                if hash != commit.hash || wasKnown {
                    segments.append(Segment(fromLane: index, toLane: index, fromY: 0, toY: 0.5, colorLane: colors[hash] ?? index, lineageHash: hash, sourceHash: sources[hash] ?? hash))
                }
                if hash != commit.hash, let target = lanes.firstIndex(of: hash) {
                    segments.append(Segment(fromLane: index, toLane: target, fromY: 0.5, toY: 1, colorLane: colors[hash] ?? index, lineageHash: hash, sourceHash: sources[hash] ?? hash))
                }
            }
            for parent in parents {
                if let target = lanes.firstIndex(of: parent) {
                    segments.append(Segment(fromLane: node, toLane: target, fromY: 0.5, toY: 1, colorLane: laneColors[parent] ?? target, lineageHash: parent, sourceHash: commit.hash))
                }
            }
            let count = max(1, before.count, lanes.count)
            maximum = max(maximum, count)
            result.append(Row(hash: commit.hash, nodeLane: node, laneCount: count, segments: segments))
        }
        rows = result
        laneCount = maximum
        frontier = lanes
    }
}
