import CoreGraphics
import Foundation

/// 1-based display numbering for `screen.shot`: display 1 is the main display,
/// the rest follow the active display list. Derived from the system at run time.
public enum DisplayLookup {
    public static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        var result = Array(ids.prefix(Int(count)))
        let main = CGMainDisplayID()
        if let index = result.firstIndex(of: main) {
            result.remove(at: index)
            result.insert(main, at: 0)
        }
        return result
    }

    public static func displayID(for number: Int?) -> CGDirectDisplayID? {
        let ids = activeDisplayIDs()
        guard let first = ids.first else { return nil }
        guard let number else {
            let main = CGMainDisplayID()
            return main != 0 ? main : first
        }
        guard number >= 1, number <= ids.count else { return nil }
        return ids[number - 1]
    }
}
