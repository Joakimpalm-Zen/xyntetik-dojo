import Foundation

extension Launcher {
    /// Nil means the stream failed or exceeded its limit. Stop the producer in either case.
    static func boundedRead(_ file: FileHandle, limit: Int) -> Data? {
        var data = Data()
        do {
            while data.count <= limit {
                guard let part = try file.read(upToCount: min(65536, limit - data.count + 1)), !part.isEmpty else { return data }
                data.append(part)
            }
        } catch { return nil }
        return nil
    }

    enum Invocation: Sendable {
        case response(Data, Int32)
        case failedToStart, tooLong
        case silent(Int)
    }

    /// Run a suite command without a shell. Limit both the reply and the time its process group can live.
    static func invoke(helper: URL, words: [String], timeout: TimeInterval, answerMax: Int,
                       environment: [String: String]? = nil) async -> Invocation {
        let child: Launcher.Detached
        do {
            child = try Launcher.Detached(spawning: helper.path, words, environment: environment)
        } catch {
            return .failedToStart
        }
        return await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            let answer = Launcher.Once(continuation)
            // Read on a thread of its own and timed on another, as the launcher's other questions are: a block
            // on a shared queue runs when the queue has a thread free, which can be after the limit.
            Thread.detachNewThread {
                guard let data = boundedRead(child.output, limit: answerMax) else {
                    answer.give(.tooLong)
                    child.stop()
                    return
                }
                child.outputEnded()
                answer.give(.response(data, child.exitCode()))
            }
            child.ifStillThere(after: timeout) { child in
                // Answered first, so that this is the answer, and not how the ended program looks.
                answer.give(.silent(Int(timeout.rounded(.up))))
                child.stop()
            }
          }
        } onCancel: {
            // Its output ends with it, so whoever reads it answers, to nobody who still listens.
            child.stop()
        }
    }
}
