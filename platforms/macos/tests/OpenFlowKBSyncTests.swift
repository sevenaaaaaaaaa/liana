import Foundation

@main
struct OpenFlowKBSyncTests {
    static func main() {
        // 1. 深链解析
        let parsed = OpenFlowKBSync.parseDeepLink("liana://connect?site=https%3A%2F%2Fnownexts.com%2F&code=ofp_liana_123456")
        precondition(parsed?.siteUrl == "https://nownexts.com")
        precondition(parsed?.code == "ofp_liana_123456")
        precondition(OpenFlowKBSync.parseDeepLink("https://nownexts.com?code=ofp_12345678") == nil)
        precondition(OpenFlowKBSync.parseDeepLink("liana://connect?site=https://nownexts.com&code=bad_code") == nil)

        // 2. 解包 PluginApiResponse 并校验单向只读契约
        let validJSON = """
        {
          "ok": true,
          "data": {
            "schema": "liana.kb.v1",
            "direction": "openflow_to_liana_readonly",
            "generated_at": "2026-12-09T00:00:00Z",
            "terms": [
              {"word": "OpenFlow", "alias": "开务", "hint": "增长操作系统"},
              {"word": "Litmus", "alias": "鹿蕊", "hint": "本地知识库"}
            ],
            "snippets": [
              {"id": "kb_1", "source": "knowledge", "title": "协议规范", "content": "单向只读", "tags": ["增长引擎", "知识库"], "updated_at": "2026-12-09T00:00:00Z"}
            ],
            "etag": "e1a2b3c4d5f60708"
          }
        }
        """.data(using: .utf8)!
        let bundle = try! OpenFlowKBSync.parseBundle(validJSON)
        precondition(bundle.schema == "liana.kb.v1")
        precondition(bundle.direction == "openflow_to_liana_readonly")
        precondition(bundle.terms.count == 2)
        precondition(bundle.etag == "e1a2b3c4d5f60708")

        // 3. 隐私红线：拒绝非单向只读方向
        let badDirectionJSON = """
        {
          "ok": true,
          "data": {
            "schema": "liana.kb.v1",
            "direction": "bidirectional_keystrokes",
            "generated_at": "2026-12-09T00:00:00Z",
            "terms": [],
            "snippets": [],
            "etag": "deadbeef"
          }
        }
        """.data(using: .utf8)!
        var rejectedPrivacy = false
        do {
            _ = try OpenFlowKBSync.parseBundle(badDirectionJSON)
        } catch OpenFlowKBSyncError.privacyViolation {
            rejectedPrivacy = true
        } catch {
            rejectedPrivacy = false
        }
        precondition(rejectedPrivacy, "必须拒绝非 openflow_to_liana_readonly 方向包")

        // 4. TSV 词包渲染与 ETag 幂等落盘
        let tsv = OpenFlowKBSync.renderDictTSV(bundle: bundle)
        precondition(tsv.contains("OpenFlow\t\t3500"))
        precondition(tsv.contains("开务\t\t3500"))
        precondition(tsv.contains("鹿蕊\t\t3500"))
        precondition(tsv.contains("增长引擎\t\t3500"))

        let tmp = NSTemporaryDirectory() + "liana-of-kb-\(UUID().uuidString)"
        let dictsDir = tmp + "/dicts"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let wrote1 = try! OpenFlowKBSync.writeBundle(bundle, dictsDir: dictsDir, cacheDir: tmp)
        precondition(wrote1 == true)
        precondition(FileManager.default.fileExists(atPath: dictsDir + "/openflow-kb.tsv"))
        precondition(FileManager.default.fileExists(atPath: tmp + "/openflow-kb.json"))

        // 相同 ETag 跳过重写
        let wrote2 = try! OpenFlowKBSync.writeBundle(bundle, dictsDir: dictsDir, cacheDir: tmp, previousEtag: bundle.etag)
        precondition(wrote2 == false)

        print("OpenFlow KB Sync (connector-liana): deep link, privacy gate, TSV render & ETag cache passed")
    }
}
