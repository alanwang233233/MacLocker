import Foundation

public enum MountPathPlanner {
    /// 规划一个不与已有路径冲突的挂载点：`<root>/MacLocker-<base>`。
    public static func uniqueMountPath(
        label: String, bsdName: String, taken: Set<String>, root: String = "/Volumes"
    ) -> String {
        let directory = root.hasSuffix("/") ? String(root.dropLast()) : root
        let base = sanitizedBase(label: label, bsdName: bsdName)
        var candidate = "\(directory)/MacLocker-\(base)"
        var suffix = 2
        while taken.contains(candidate) {
            candidate = "\(directory)/MacLocker-\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// base 优先用 label（清洗后），清洗后为空回退 bsdName。
    private static func sanitizedBase(label: String, bsdName: String) -> String {
        var sanitized = label
            .replacingOccurrences(of: "[/:\\s]+", with: "-", options: .regularExpression)
        sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return sanitized.isEmpty ? bsdName : sanitized
    }
}
