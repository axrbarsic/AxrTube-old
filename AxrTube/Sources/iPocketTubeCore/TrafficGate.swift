import Foundation
import os

/// Единая точка, через которую фоновые потребители узнают о «Боевом режиме».
/// Читается с любого потока; записывает её только хранилище настроек.
public enum TrafficGate {
    private static let state = OSAllocatedUnfairLock(initialState: false)

    /// Режим включён: разрешены только звук и то, что пользователь запросил сам.
    public static var isCombat: Bool { state.withLock { $0 } }

    public static func setCombat(_ active: Bool) { state.withLock { $0 = active } }
}
