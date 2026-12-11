import Foundation

/// 密码库核心逻辑回归：导入格式识别 / 加解密封装 / 授权 TTL / 搜索排序。
@main
struct VaultCoreTests {
    static func main() {
        // Bitwarden CSV（带引号与逗号转义）
        let bitwardenCSV = """
        folder,favorite,type,name,notes,fields,login_uri,login_username,login_password
        "",false,login,"Mail, Work","","","https://mail.work.example.com","ops@work.example.com","p@ss w0rd",team notes
        "",false,login,GitHub,"","","https://github.com","octocat","hunter2"
        """
        let entriesA = try! VaultImporter.parse(Data(bitwardenCSV.utf8))
        precondition(entriesA.count == 2, "Bitwarden CSV 应解析出 2 条")
        precondition(entriesA[0].domain == "mail.work.example.com", "域名应从 URI 提取")
        precondition(entriesA[0].password == "p@ss w0rd", "引号内逗号不应拆列")
        precondition(entriesA[1].username == "octocat")

        // KeePass CSV（Title/UserName/Password/URL/Notes 列名）
        let keepassCSV = "\"Account\",\"Login Name\",\"Password\",\"Web Site\",\"Comments\"\n\"公司邮箱\",\"me@corp.cn\",\"mail-pass!\",\"https://mail.corp.example\",\"\"\n"
        let entriesB = try! VaultImporter.parse(Data(keepassCSV.utf8))
        precondition(entriesB.count == 1, "KeePass 表头应能识别")
        precondition(entriesB[0].username == "me@corp.cn" && entriesB[0].password == "mail-pass!", "KeePass 列映射应正确")

        // Bitwarden JSON
        let json = #"{"items":[{"id":"1","name":"服务器","login":{"username":"root","password":"s3cret","uris":[{"uri":"https://10.0.0.2"}]}}]}"#.data(using: .utf8)!
        let entriesC = try! VaultImporter.parse(json)
        precondition(entriesC.count == 1 && entriesC[0].username == "root" && entriesC[0].password == "s3cret", "JSON items 应解析")

        // 域名清洗：www 前缀去掉、纯 host 保留
        precondition(VaultImporter.extractDomain(from: "https://www.example.org/login") == "example.org", "www 前缀应去掉")
        precondition(VaultImporter.extractDomain(from: "corp.local") == "corp.local", "无 scheme 也应识别")

        // 加解密封装：正确密码往返一致；错误密码报错
        let entries = [VaultEntry(id: "1", title: "测试", domain: "example.org", username: "u", password: "p", notes: "")]
        let sealed = try! VaultCrypto.seal(entries, passphrase: "主密码123")
        let opened = try! VaultCrypto.open(sealed, passphrase: "主密码123")
        precondition(opened == entries, "正确密码应能解开")
        do {
            _ = try VaultCrypto.open(sealed, passphrase: "错误密码")
            precondition(false, "错误密码应抛错")
        } catch {}
        // 盐随机：两次 seal 产生不同密文
        let sealed2 = try! VaultCrypto.seal(entries, passphrase: "主密码123")
        precondition(sealed != sealed2, "随机盐应使两次加密密文不同")

        // 畸形超高 iterations 信封必须安全拒绝，不能溢出崩掉或卡死线程
        let crafted = VaultEnvelope(version: 1, iterations: Int(UInt32.max) + 100, salt: Data(repeating: 1, count: 16), sealed: Data(repeating: 2, count: 32))
        if let craftedData = try? JSONEncoder().encode(crafted) {
            do {
                _ = try VaultCrypto.open(craftedData, passphrase: "主密码123")
                precondition(false, "越界 iterations 应抛错")
            } catch {}
        }

        // 授权信封：TTL 钳制与校验
        let envelope = VaultGrantEnvelope(entries: entries, now: 1000, ttl: 120)
        precondition(envelope.expiresAt == 1120, "TTL 120 秒")
        precondition(envelope.validate(now: 1050), "有效期内通过")
        precondition(!envelope.validate(now: 1300), "过期拒绝")

        // 搜索排序：域名前缀 > 标题包含 > 用户名包含
        let list = [
            VaultEntry(id: "1", title: "Zeta", domain: "zzz.io", username: "alpha", password: "p1", notes: ""),
            VaultEntry(id: "2", title: "Mail", domain: "mail.zzz.io", username: "beta", password: "p2", notes: ""),
            VaultEntry(id: "3", title: "Alpha", domain: "aaa.io", username: "zeta-user", password: "p3", notes: ""),
        ]
        let hits = VaultSearch.filter(list, query: "zzz")
        precondition(hits.first?.title == "Zeta", "域名前缀命中排第一")

        print("密码库核心：导入格式 / 加密封装 / 授权 TTL / 搜索排序 全部通过")
    }
}
