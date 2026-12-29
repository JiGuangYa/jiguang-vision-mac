import Foundation

/// One grammar for processing, the reference frame and independent audits.
package struct VideoGeometryArguments {
    package static let switches: Set<String> = ["--flip-horizontal", "--flip-vertical"]
    private var seen: Set<String> = []
    package private(set) var value: VideoGeometry

    package init(_ initial: VideoGeometry = .init()) { value = initial }

    package mutating func consume(_ tokens: [String], index: inout Int) throws -> Bool {
        let flag = tokens[index]
        guard Self.switches.contains(flag) || ["--crop", "--crop-aspect", "--rotate"].contains(flag) else { return false }
        guard seen.insert(flag).inserted else { throw ProcessorError.invalidOptions("请勿重复指定 \(flag)") }
        guard !seen.isSuperset(of: ["--crop", "--crop-aspect"]) else {
            throw ProcessorError.invalidOptions("--crop 和 --crop-aspect 只能选一个")
        }
        index += 1
        if Self.switches.contains(flag) {
            if !seen.contains("--rotate"), value.rotation == .automatic { value.rotation = .original }
            if flag == "--flip-horizontal" { value.flipHorizontal = true }
            else { value.flipVertical = true }
        } else {
            guard tokens.indices.contains(index), !tokens[index].isEmpty, !tokens[index].hasPrefix("--") else {
                throw ProcessorError.invalidOptions("\(flag) 缺少值")
            }
            let word = tokens[index]
            index += 1
            switch flag {
            case "--crop" where word == "off": value.crop = .off
            case "--crop" where word == "auto": value.crop = .automatic
            case "--crop":
                let p = word.split(separator: ":", omittingEmptySubsequences: false)
                guard p.count == 4, let top = Int(p[0]), let right = Int(p[1]), let bottom = Int(p[2]), let left = Int(p[3]) else {
                    throw ProcessorError.invalidOptions("--crop 需要 off、auto 或上:右:下:左四个整数像素")
                }
                value.crop = .margins(.init(top: top, right: right, bottom: bottom, left: left))
            case "--crop-aspect":
                let p = word.split(separator: ":", omittingEmptySubsequences: false)
                guard p.count == 2, let w = Int(p[0]), let h = Int(p[1]) else {
                    throw ProcessorError.invalidOptions("--crop-aspect 需要宽:高两个正整数，例如 16:9")
                }
                value.crop = .aspect(width: w, height: h)
            default:
                guard let rotation = VideoGeometry.Rotation(rawValue: word) else {
                    throw ProcessorError.invalidOptions("--rotate 需要 auto、0、90、180 或 270")
                }
                value.rotation = rotation
                if rotation == .automatic, Self.switches.isDisjoint(with: seen) {
                    value.flipHorizontal = false
                    value.flipVertical = false
                }
            }
        }
        if let issue = value.validationIssue { throw ProcessorError.invalidOptions(issue) }
        return true
    }
}
