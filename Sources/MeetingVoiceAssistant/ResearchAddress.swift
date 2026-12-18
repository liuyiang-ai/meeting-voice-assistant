import Foundation

enum ResearchAddress {
    nonisolated static func skip(topic: String, kind: String) -> Bool {
        guard kind.trimmingCharacters(in: .whitespacesAndNewlines) != "手动添加" else { return false }

        // Ignore spacing and punctuation around a mention, including between a name and title.
        let compact = topic.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0)
        }.map(String.init).joined()
        guard !compact.isEmpty else { return false }
        if ["小米", "小鹏", "小红书", "老虎", "小度", "小智", "小马", "老干妈", "小牛"].contains(compact),
           kind != "人物" { return false }
        let patterns = [
            #"(?i)^(?:CEO|CFO|COO|CTO|董事长|董事|总经理|副总经理|经理|总裁|副总裁|主席|副主席|主任|副主任|老师|教授|医生|老板|负责人|领导|同事|各位|大家|先生|女士)$"#,
            #"^(?:[\p{Han}]{1,2}|[xX])(?:总|哥|姐|老师|主任|董事长|总经理)$"#,
            #"^[老小][张王李陈刘赵周吴郑黄杨徐孙马朱胡郭何林高罗梁宋唐许邓冯韩曹彭曾肖田董潘袁蔡蒋余于杜叶程苏魏吕丁沈任姚卢姜崔钟谭陆汪范金石廖贾夏韦付方白邹段雷侯秦江史顾毛郝邵邱戴严]$"#,
            #"^[老小][\p{Han}][老小][\p{Han}]$"#,
            #"^[赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章云苏潘葛奚范彭郎鲁韦昌马苗凤花方俞任袁柳唐罗薛伍余米贝姚孟顾尹江钟赵欧郭林何高梁宋唐许邓冯韩于傅曾程蔡彭萧田董袁潘俞于任史戴金石廖贾夏韦付方邵龚汪毛白侯邢谭黄姚秦邱段雷龙黎贺彭赖龚文智覃洪屈钱汤尹黎易常武乔贺邱邵顾孟万段雷钱龙叶陆邵].(?:工|先生|女士|博士)$"#,
            #"^[赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章云苏潘葛奚范彭郎鲁韦昌马苗凤花方俞任袁柳唐罗薛伍余米贝姚孟顾尹江钟欧郭林高梁宋邓于傅曾程蔡萧田董史戴石廖贾夏付邵龚汪毛白侯邢谭黄邱段雷龙黎贺赖文智覃洪屈汤易常武乔叶陆]工$"#,
            #"^[\p{Han}]{1,20}(?:公司|集团|单位|部门|团队|机构)的[\p{Han}]{1,2}(?:总|哥|姐|老师|主任|董事长|总经理)$"#
        ]
        return patterns.contains { compact.range(of: $0, options: .regularExpression) != nil }
    }
}
