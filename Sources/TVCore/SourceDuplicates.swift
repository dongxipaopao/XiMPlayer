import Foundation

/// Sources that several subscriptions list under the same name: one of them is kept, the others can be hidden.
public enum SourceDuplicates {
    /// The name a source is told apart by: its own name without a leading emoji, taglines or punctuation ("🌕┃片单┃精选" is "片单").
    public static func identity(_ name: String) -> String {
        let first = name.split(whereSeparator: { character in
            "|｜丨¦·・".contains(character) || character.unicodeScalars.allSatisfy { (0x2500...0x257F).contains($0.value) }
        }).map { String($0) }.first { part in part.contains { $0.isLetter || $0.isNumber } } ?? name
        return first.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// The sources to hide so each name is listed once. The one kept is the fastest known (`latency`), else the first listed;
    /// a source with no letters in its name is never a duplicate.
    public static func extras(_ sites: [Site], latency: (Site) -> Double? = { _ in nil }) -> [Site] {
        var groups: [String: [Site]] = [:]
        var order: [String] = []
        var seen = Set<Site.ID>()
        for site in sites where seen.insert(site.id).inserted {
            let name = identity(site.name)
            guard !name.isEmpty else { continue }
            if groups[name] == nil { order.append(name) }
            groups[name, default: []].append(site)
        }
        var extras: [Site] = []
        for name in order {
            guard let group = groups[name], group.count > 1 else { continue }
            let keep = group.enumerated().min { left, right in
                let a = latency(left.element), b = latency(right.element)
                switch (a, b) {
                case let (a?, b?) where a != b: return a < b
                case (.some, nil): return true
                case (nil, .some): return false
                default: return left.offset < right.offset
                }
            }!.element
            extras += group.filter { $0.id != keep.id }
        }
        return extras
    }
}
