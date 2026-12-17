public enum PendantUUIDs {
    public static let service = "632DE001-604C-446B-A80F-7963E950F3FB"
    public static let tx = "632DE002-604C-446B-A80F-7963E950F3FB"
    public static let rx = "632DE003-604C-446B-A80F-7963E950F3FB"
}

public enum PendantAudioFormat {
    public static let sampleRate = 16_000
    public static let channels = 1
    public static let framesPerSecond = 50
    public static let opusGranuleIncrement: UInt64 = 960
}
