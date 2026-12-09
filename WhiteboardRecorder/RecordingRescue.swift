import AppKit

/// The server keeps no copy of the audio, so an `.m4a` the user does not know
/// about is a lost meeting. This is the pair of safety nets that sit outside the
/// normal flow: the hand-off when the app is quit mid-flight, and the sweep at
/// launch that picks up whatever an earlier run never handed over.
extension MenuBarController {

    // MARK: - Quitting mid-flight

    /// Called from `applicationShouldTerminate`. `NSApplication.terminate` does
    /// not unwind anything: without this the capture object is never released,
    /// `AudioFileWriter.finish()` never runs, and the file is left without its
    /// `moov` atom — a file no player can open, in a folder nothing lists,
    /// with the user told nothing and the ESP32 still red.
    ///
    /// So the exit is held back until the capture is closed properly, the file
    /// is in the user's save folder, the light is out and the user has been
    /// told where the meeting went.
    func prepareForTermination() -> NSApplication.TerminateReply {
        // Anything queued is already on disk and resumes at the next launch;
        // stopping only spares the server a request cut in half.
        uploads.stop()

        if case .idle = flow.state { return .terminateNow }

        var exchanges: [AssistantExchange] = []

        switch flow.state {
        case .configuring, .recording:
            // Closes the encoder and finalises the container. Even when it
            // throws, the partial file it names is worth rescuing.
            do {
                currentFileURL = try capture.stop()
            } catch {
                currentFileURL = partialFileURL(for: error)
            }
            // Closes the worker's stdin and the claude process; both also
            // exit on their own when the app goes, from the closed pipes.
            assistant.recordingStopped()
            // Mid-recording they are still in the assistant; once stopped,
            // the configuration window holds them. Either way no upload
            // follows, so they go beside the rescued audio.
            exchanges = finishedExchanges + assistant.takeExchanges()
            finishedExchanges = []
        case .idle, .failed:
            // Capture already stopped; `currentFileURL` is the partial file the
            // capture-failure alert is holding.
            break
        }

        let typedTitle = configurationWindow?.typedTitle ?? ""
        configurationWindow?.close()

        let destination = moveCurrentFileToSaveFolder()
        turnOffESP32AndWait()

        let audio = destination ?? preferences.saveFolder.appendingPathComponent("\(suggestedFileName()).m4a")
        let savedExchanges = saveExchanges(exchanges, title: typedTitle.isEmpty ? "Meeting" : typedTitle,
                                           startedAt: startedAt ?? Date(), beside: audio)
        let exchangesNote = savedExchanges.map { "\n\n" + $0 } ?? ""

        if let destination {
            // Named by folder and file rather than by full path: inside the
            // sandbox `~/Downloads` resolves to a container path the user has
            // never seen and cannot match to anything in Finder.
            showAlert(title: "Recording kept safe",
                      message: """
                      The recording in progress was stopped cleanly and moved to \
                      \(saveFolderDisplayName), under the name:

                      \(destination.lastPathComponent)
                      """ + exchangesNote)
        } else if currentFileURL == nil {
            showAlert(title: "Recording lost",
                      message: "The recording in progress could not be rescued: no audio file was found." + exchangesNote)
        } else if let savedExchanges {
            showAlert(title: "The assistant's answers", message: savedExchanges)
        }
        // Otherwise the move failed and `moveCurrentFileToSaveFolder` has
        // already told the user where the file still is.

        return .terminateNow
    }

    /// Everything above runs synchronously on purpose. Deferring the work with
    /// `.terminateLater` looks like the tidier option, but the window it opens
    /// is pumped by `-[NSApplication _shouldTerminate]` in a private event mode
    /// that never services the main dispatch queue: a `Task { @MainActor }`
    /// scheduled there never runs, `reply(toApplicationShouldTerminate:)` is
    /// never sent, and the app hangs on quit forever. So the one asynchronous
    /// step — the ESP32 request — is awaited off the main thread and bounded.
    private func turnOffESP32AndWait() {
        guard let host = preferences.esp32Host else { return }
        let display = ESP32Display(host: host)
        let finished = DispatchSemaphore(value: 0)
        Task.detached {
            await display.setRecording(false)
            finished.signal()
        }
        // The request itself times out at 2s; this only guarantees that a quit
        // can never be held up by the gadget.
        _ = finished.wait(timeout: .now() + 3)
    }

    // MARK: - Sweeping what an earlier run left behind

    /// Run once at launch. Anything left in the recordings folder was stranded
    /// by a crash, a kill or a move that failed; nothing else in the app ever
    /// lists that folder, so without this those files stay there invisibly
    /// forever. They are moved into the save folder and named once, out loud.
    func sweepStrandedRecordings() {
        // Files still in the upload queue are not stranded: they resume next.
        let queued = uploads.referencedFileNames
        let stranded = RecordingStorage.strandedFiles().filter { !queued.contains($0.lastPathComponent) }
        guard !stranded.isEmpty else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"

        var moved: [URL] = []
        var failures = 0
        for file in stranded {
            // The meeting's title is long gone; its date is not.
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
            let destination = uniqueURL(in: preferences.saveFolder,
                                        name: "recovered-meeting-\(formatter.string(from: date))")
            do {
                try FileManager.default.moveItem(at: file, to: destination)
                moved.append(destination)
            } catch {
                failures += 1
            }
        }

        var lines: [String] = []
        if !moved.isEmpty {
            let headline = moved.count == 1
                ? "A recording from an earlier session was found and moved to"
                : "\(moved.count) recordings from earlier sessions were found and moved to"
            lines.append("""
            \(headline) \(saveFolderDisplayName):

            \(moved.map(\.lastPathComponent).joined(separator: "\n"))
            """)
        }
        if failures > 0 {
            lines.append("""
            \(failures) file(s) could not be moved and are still here:

            \(RecordingStorage.directory.path)
            """)
        }

        guard !lines.isEmpty else { return }
        showAlert(title: moved.isEmpty ? "Recordings to recover" : "Recordings recovered",
                  message: lines.joined(separator: "\n\n"))
    }
}
