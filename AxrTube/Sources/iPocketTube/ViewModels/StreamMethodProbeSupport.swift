import iPocketTubeCore

/// Поддержка `--uitesting-force-stream-method=<клиент>`: плеер спрашивает
/// только названного клиента YouTube, и тест видит, какой из них работает.
public enum StreamMethodProbeSupport {
    // Пишется один раз при запуске приложения, до параллельной работы.
    nonisolated(unsafe) public static var forcedStreamMethod: String?

    static var forcedClient: StreamClient? { forcedStreamMethod.flatMap(StreamClient.init(rawValue:)) }
}
