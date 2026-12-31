extension RenderText {
    /// What stands for each character of a password, as the text fields of the system draw it: on the Mac, the bullet
    /// that the system font keeps for it, which AppKit uses; elsewhere, the bullet of Unicode.
    #if os(macOS)
    public static let secureBullet: Character = "\u{F79A}"
    #else
    public static let secureBullet: Character = "\u{2022}"
    #endif
}
