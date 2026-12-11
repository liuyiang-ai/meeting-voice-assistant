import SwiftUI

enum MeetingTypography {
    static let micro = Font.system(size: 10)
    static let caption = Font.system(size: 12)
    static let control = Font.system(size: 13)
    static let controlEmphasis = Font.system(size: 13, weight: .medium)
    static let bodySize: CGFloat = 15
    static let body = Font.system(size: bodySize)
    static let bodyEmphasis = Font.system(size: bodySize, weight: .medium)
    static let sectionTitle = Font.system(size: 16, weight: .semibold)
    static let paneTitle = Font.system(size: 17, weight: .semibold)
    static let dialogTitle = Font.system(size: 17, weight: .semibold)
    static let transcriptSize: CGFloat = 16
}
