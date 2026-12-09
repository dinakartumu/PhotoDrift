import Foundation

nonisolated struct ShuffleSelection: Sendable {
    private(set) var recentHistory: [String] = []
    let maxHistorySize: Int

    init(maxHistorySize: Int = 20) {
        self.maxHistorySize = maxHistorySize
    }

    /// Picks a photo not shown recently, preferring one already downloaded so the shuffle
    /// skips the network. Prefetch picks its photos at random from the same candidates,
    /// so preferring them keeps the choice random.
    mutating func select(
        from pool: [UnifiedPool.PoolEntry],
        preferring downloadedIDs: Set<String> = []
    ) -> UnifiedPool.PoolEntry? {
        guard !pool.isEmpty else { return nil }
        let candidates = pool.filter { !recentHistory.contains($0.id) }
        let available = candidates.isEmpty ? pool : candidates
        if let ready = available.filter({ downloadedIDs.contains($0.id) }).randomElement() {
            return ready
        }
        return available.randomElement()
    }

    mutating func addToHistory(_ id: String) {
        recentHistory.append(id)
        if recentHistory.count > maxHistorySize {
            recentHistory.removeFirst()
        }
    }
}
