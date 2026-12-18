import Testing
@testable import MeetingVoiceAssistant

struct ResearchAddressTests {
    @Test func titlesAndRoles() {
        for topic in ["张总", "智超总", "至少总", "王哥", "李姐", "刘老师", "陈主任",
                      "张工", "老张", "小李", "老张小李", "小邓总", "董事长", "CEO",
                      "某公司的张总", " 张 · 总，", "（王 老师）", "ceo"] {
            #expect(ResearchAddress.skip(topic: topic, kind: "人物"), "\(topic)")
        }
    }

    @Test func misclassifiedTitles() {
        for kind in ["公司", "组织", "事件"] {
            #expect(ResearchAddress.skip(topic: "张总", kind: kind))
            #expect(ResearchAddress.skip(topic: "CEO", kind: kind))
        }
    }

    @Test func preservesNamesBrandsAndEvents() {
        for topic in ["张三", "李明华", "欧阳修", "老干妈", "哥伦比亚", "腾讯公司",
                      "阿里巴巴集团", "张总宣布启动项目", "董事长出席发布会",
                      "某公司董事长辞职", "CEO 发布新战略", ""] {
            #expect(!ResearchAddress.skip(topic: topic, kind: "事件"), "\(topic)")
        }
    }

    @Test func preservesManualEntries() {
        for topic in ["张总", "董事长", "CEO", "老张"] {
            #expect(!ResearchAddress.skip(topic: topic, kind: "手动添加"), "\(topic)")
        }
    }
}
