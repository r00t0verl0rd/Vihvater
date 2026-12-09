import Foundation

// Shared settings, display and DSP for microphone recording and editor.
enum AudioGain {
    static let minimum = -60.0
    static let maximum = 18.0
    static let presets = [minimum,0.0,6.0,maximum]
    static func presetLabel(_ db:Double) -> String { db <= minimum ? "−∞" : (db > 0 ? "+" : "") + String(format:"%.0f дБ",db) }
    static let maximumLinear = pow(10.0,maximum/20)
    static let overloadMessage = "Риск клиппинга: пик ≥ 0 dBFS"
    static func clamp(_ db:Double) -> Double { db.isFinite ? min(maximum,max(minimum,db)) : 0 }
    static func linear(_ db:Double) -> Double { let db = clamp(db); return db <= minimum ? 0 : pow(10,db/20) }
    static func db(_ gain:Double) -> Double { gain > 0 ? max(minimum,min(maximum,20*log10(gain))) : minimum }
    static func label(_ gain:Double) -> String { gain <= 0 ? "−∞ дБ" : String(format:"%+.1f дБ",db(gain)) }
    static func peakDB(_ peak:Double) -> Double { peak > 0 && peak.isFinite ? max(minimum,20*log10(peak)) : minimum }
    static func meter(_ peak:Double) -> Double { min(1,max(0,(peakDB(peak)-minimum)/(-minimum))) }
    static func peakLabel(_ peak:Double) -> String { String(format:"%.1f dBFS",peakDB(peak)) }
    static func overloaded(_ peak:Double) -> Bool { peak >= 1 }
    static func apply(_ samples:inout [Float],gain:Float) {
        samples.withUnsafeMutableBufferPointer { VihvaterPCMApplyGain($0.baseAddress,$0.count,gain) }
    }
}
typealias EditorGain = AudioGain
