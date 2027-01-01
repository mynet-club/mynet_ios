import Foundation

/// Versions of the native components selected for this app build.
enum ReleaseComponents {
    private struct Inputs: Decodable {
        let display_name: String
        let components: [String: String]
    }

    private static let inputs: Inputs? = {
        guard let url = Bundle.main.url(forResource: "release-inputs", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let inputs = try? JSONDecoder().decode(Inputs.self, from: data) else {
            return nil
        }
        return inputs
    }()

    static var displayName: String { (inputs?.display_name ?? "MyNet") + " · " + ReleaseBuild.id }

    static let summary: String = {
        guard let inputs else { return "内嵌组件版本未提供" }
        let names = [("agent", "本机服务 Agent"), ("gnb", "组网内核 GNB"),
                     ("gnb_protocol", "组网协议"), ("utc", "加速引擎 UTC")]
        return names.map { key, label in
            "\(label)：\(inputs.components[key] ?? "未提供")"
        }.joined(separator: "\n")
    }()
}
