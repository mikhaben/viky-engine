extension RustCloudSTTEngine.WordTimings {
    public static let groq = requested(with: [
        "response_format": "verbose_json", "timestamp_granularities[]": "word",
    ])
}
