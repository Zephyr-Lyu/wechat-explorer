import Foundation
import Testing
@testable import WeChatExplorerCore

@Suite("MessageXMLParser Tests")
struct MessageXMLParserTests {
    @Test("Parses group message sender prefix and plain text")
    func parseGroupText() {
        let parsed = MessageXMLParser.parse(
            rawContent: "wxid_alice:\n晚上一起吃饭吗？",
            localType: 1,
            isGroup: true
        )
        #expect(parsed.senderPrefix == "wxid_alice")
        #expect(parsed.kind == .text)
        #expect(parsed.text == "晚上一起吃饭吗？")
    }

    @Test("Parses quoted reply (appmsg type 57)")
    func parseQuotedReply() {
        let xml = """
        <msg><appmsg><title>好的，没问题</title><type>57</type><refermsg><type>1</type><svrid>123456</svrid><displayname>Alice</displayname><content>明天上午开会</content></refermsg></appmsg></msg>
        """
        let parsed = MessageXMLParser.parse(rawContent: xml, localType: (57 << 32) | 49, isGroup: false)
        #expect(parsed.kind == .quoted)
        #expect(parsed.text == "好的，没问题")
        #expect(parsed.quoted?.senderName == "Alice")
        #expect(parsed.quoted?.content == "明天上午开会")
        #expect(parsed.quoted?.serverId == "123456")
    }

    @Test("Parses article link (appmsg type 5)")
    func parseLink() {
        let xml = """
        <msg><appmsg><title><![CDATA[Swift 6 并发指南]]></title><des>深入理解 Actor</des><type>5</type><url><![CDATA[https://swift.org/concurrency]]></url></appmsg></msg>
        """
        let parsed = MessageXMLParser.parse(rawContent: xml, localType: 49, isGroup: false)
        #expect(parsed.kind == .link)
        #expect(parsed.link?.title == "Swift 6 并发指南")
        #expect(parsed.link?.description == "深入理解 Actor")
        #expect(parsed.link?.url == "https://swift.org/concurrency")
    }

    @Test("Parses file attachment (appmsg type 6)")
    func parseFile() {
        let xml = """
        <msg><appmsg><title>report.pdf</title><type>6</type><appattach><totallen>20480</totallen><fileext>pdf</fileext></appattach></appmsg></msg>
        """
        let parsed = MessageXMLParser.parse(rawContent: xml, localType: 49, isGroup: false)
        #expect(parsed.kind == .file)
        #expect(parsed.file?.filename == "report.pdf")
        #expect(parsed.file?.fileExtension == "pdf")
        #expect(parsed.file?.sizeBytes == 20480)
    }

    @Test("Parses image, voice, forwarded, and system messages")
    func parseMisc() {
        let img = MessageXMLParser.parse(rawContent: "<msg><img md5=\"ABCDEF1234\" /></msg>", localType: 3, isGroup: false)
        #expect(img.kind == .image)
        #expect(img.image?.md5 == "abcdef1234")

        let voice = MessageXMLParser.parse(rawContent: "<msg><voicemsg voicelength=\"6400\" /><voicetrans>你好世界</voicetrans></msg>", localType: 34, isGroup: false)
        #expect(voice.kind == .voice)
        #expect(voice.voiceDurationSeconds == 6.4)
        #expect(voice.voiceTranscript == "你好世界")

        let fwd = MessageXMLParser.parse(rawContent: "<msg><appmsg><type>19</type><title>群聊的聊天记录</title><des>Alice: 你好</des></appmsg></msg>", localType: 49, isGroup: false)
        #expect(fwd.kind == .forwarded)
        #expect(fwd.text.contains("群聊的聊天记录"))

        let sys = MessageXMLParser.parse(rawContent: "<sysmsg><revokemsg>Alice 撤回了一条消息</revokemsg></sysmsg>", localType: 10002, isGroup: true)
        #expect(sys.kind == .system)
        #expect(sys.text == "Alice 撤回了一条消息")
    }
}
