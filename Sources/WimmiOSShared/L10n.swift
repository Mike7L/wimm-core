import Foundation

/// Type-safe accessors for localized strings.
/// This file mimics what tools like SwiftGen generate.

private class BundleToken {}

private let l10nBundle: Bundle = {
    let bundleName = "Wimm_Wimm"
    
    let candidates = [
        Bundle.main.resourceURL,
        Bundle(for: BundleToken.self).resourceURL,
        Bundle.main.bundleURL,
        Bundle.main.resourceURL?.appendingPathComponent("Resources")
    ]
    
    for candidate in candidates {
        let bundlePath = candidate?.appendingPathComponent(bundleName + ".bundle")
        if let bundle = bundlePath.flatMap(Bundle.init(url:)) {
            return bundle
        }
    }
    
    if Bundle.main.path(forResource: "Localizable", ofType: "strings") != nil ||
       Bundle.main.path(forResource: "en", ofType: "lproj") != nil {
        return .main
    }
    
#if SWIFT_PACKAGE
    return .module
#else
    return .main
#endif
}()

@inline(__always)
private func NSLocalizedString(_ key: String, comment: String) -> String {
    Foundation.NSLocalizedString(key, tableName: nil, bundle: l10nBundle, value: key, comment: comment)
}

internal enum L10n {
    internal enum PersonalDocument {
        static let title = NSLocalizedString("personal_document.title", comment: "Personal document window")
        static let choose = NSLocalizedString("personal_document.choose", comment: "Choose Markdown file")
        static let chooseDescription = NSLocalizedString("personal_document.choose_description", comment: "Empty window")
        static let fromMac = NSLocalizedString("personal_document.from_mac", comment: "iOS: show the copy the Mac publishes")
        static let notSyncedYet = NSLocalizedString("personal_document.not_synced_yet", comment: "iOS: no copy from the Mac yet")
        static func syncedFromMac(_ when: String) -> String {
            String(format: NSLocalizedString("personal_document.synced_from_mac", comment: "iOS: when the Mac published the copy"), when)
        }

        enum Speech {
            static let readFromHere = NSLocalizedString("personal_document.speech.read_from_here", comment: "Read aloud from this paragraph and continue")
            static let readDocument = NSLocalizedString("personal_document.speech.read_document", comment: "Read document aloud from the beginning")
            static let stop = NSLocalizedString("personal_document.speech.stop", comment: "Stop reading aloud")
        }
    }

    internal enum Common {
        internal static let copy = NSLocalizedString("common.copy", comment: "Copy button")
        internal static let ok = NSLocalizedString("common.ok", comment: "OK button")
        internal static let cancel = NSLocalizedString("common.cancel", comment: "Cancel button")
        internal static let done = NSLocalizedString("common.done", comment: "Done button")
        internal static let delete = NSLocalizedString("common.delete", comment: "Delete button")
    }

    internal enum Reader {
        internal enum NoteView {
            internal static let saved = NSLocalizedString("reader.note_view.saved", comment: "Autosave status")

            internal enum Variants {
                internal static let transcriptions = NSLocalizedString("reader.note_view.variants.transcriptions", comment: "Note text variants")
                internal static let current = NSLocalizedString("reader.note_view.variants.current", comment: "Note text variants")
                internal static let realtime = NSLocalizedString("reader.note_view.variants.realtime", comment: "Note text variants: live text captured while recording")
                internal static let local = NSLocalizedString("reader.note_view.variants.local", comment: "Note text variants: latest on-device file transcription")
                internal static let cloud = NSLocalizedString("reader.note_view.variants.cloud", comment: "Note text variants: latest cloud file transcription")
                internal static let currentRun = NSLocalizedString("reader.note_view.variants.current_run", comment: "Note text variants: tag on the run the note was built from")
                internal static let previous = NSLocalizedString("reader.note_view.variants.previous", comment: "Note text variants")
                internal static func speakers(_ count: Int) -> String {
                    String(format: NSLocalizedString("reader.note_view.variants.speakers", comment: "Transcript split by speaker; %d = number of speakers"), count)
                }
                internal static func speakerLabel(_ number: Int) -> String {
                    String(format: NSLocalizedString("reader.note_view.variants.speaker_label", comment: "Label before a speaker's turn; %d = speaker number"), number)
                }
                internal static let sameAsText = NSLocalizedString("reader.note_view.variants.same_as_text", comment: "Note text variants")
                internal static let useAsText = NSLocalizedString("reader.note_view.variants.use_as_text", comment: "Note text variants")
            }
        }
    }

    internal enum HUD {
        internal enum Error {
            internal static let recordingFailed = NSLocalizedString("hud.error.recording_failed", comment: "HUD error: recording failed")
        }
    }

    internal enum iOS {
        internal enum Queue {
            internal static let title = NSLocalizedString("ios.queue.title", comment: "iOS processing queue")
            internal static let findUnprocessed = NSLocalizedString("ios.queue.find_unprocessed", comment: "iOS processing queue")
            internal static let findFooter = NSLocalizedString("ios.queue.find_footer", comment: "iOS processing queue")
            internal static let empty = NSLocalizedString("ios.queue.empty", comment: "iOS processing queue")
            internal static let backgroundFooter = NSLocalizedString("ios.queue.background_footer", comment: "iOS processing queue")
            internal static let retry = NSLocalizedString("ios.queue.retry", comment: "iOS processing queue")
            internal static let clearFinished = NSLocalizedString("ios.queue.clear_finished", comment: "iOS processing queue")
            internal static let finished = NSLocalizedString("ios.queue.finished", comment: "iOS processing queue")
            internal static let pause = NSLocalizedString("ios.queue.pause", comment: "iOS processing queue")
            internal static let start = NSLocalizedString("ios.queue.start", comment: "iOS processing queue")
            internal static func addTitle(_ count: Int) -> String {
                let format = NSLocalizedString("ios.queue.add_title_fmt", comment: "iOS processing queue")
                return String(format: format, locale: Locale.current, count)
            }
            internal static func addAndStart(_ count: Int) -> String {
                let format = NSLocalizedString("ios.queue.add_and_start_fmt", comment: "iOS processing queue")
                return String(format: format, locale: Locale.current, count)
            }
            internal static let addOnly = NSLocalizedString("ios.queue.add_only", comment: "iOS processing queue")
            internal static func addMessage(_ model: String, cloud: Bool) -> String {
                let format = cloud
                    ? NSLocalizedString("ios.queue.add_cloud_fmt", comment: "Confirm cloud transcription")
                    : NSLocalizedString("ios.queue.add_local_fmt", comment: "Confirm on-device transcription")
                return String(format: format, locale: Locale.current, model)
            }
            internal static let nothingFound = NSLocalizedString("ios.queue.nothing_found", comment: "iOS processing queue")
            internal static let running = NSLocalizedString("ios.queue.running", comment: "iOS processing queue")
            internal static let pausing = NSLocalizedString("ios.queue.pausing", comment: "iOS processing queue")
            internal static let paused = NSLocalizedString("ios.queue.paused", comment: "iOS processing queue")
            internal static let queued = NSLocalizedString("ios.queue.queued", comment: "iOS processing queue")
            internal static let kindAuto = NSLocalizedString("ios.queue.kind_auto", comment: "iOS processing queue")
        }
        internal enum Settings {
            internal static let title = NSLocalizedString("ios.settings.title", comment: "iOS models and re-run")
            internal static let modelsHeader = NSLocalizedString("ios.settings.models_header", comment: "iOS models and re-run")
            internal static let modelsFooter = NSLocalizedString("ios.settings.models_footer", comment: "iOS models and re-run")
            internal static let transcriptionModel = NSLocalizedString("ios.settings.transcription_model", comment: "iOS models and re-run")
            internal static let geminiFooter = NSLocalizedString("ios.settings.gemini_footer", comment: "iOS models and re-run")
            internal static let keySaved = NSLocalizedString("ios.settings.key_saved", comment: "iOS models and re-run")
            internal static let removeKey = NSLocalizedString("ios.settings.remove_key", comment: "iOS models and re-run")
            internal static let pasteKey = NSLocalizedString("ios.settings.paste_key", comment: "iOS models and re-run")
            internal static let saveKey = NSLocalizedString("ios.settings.save_key", comment: "iOS models and re-run")
            internal static let searchModels = NSLocalizedString("ios.settings.search_models", comment: "iOS models and re-run")
            internal static let microphoneHeader = NSLocalizedString("ios.settings.microphone_header", comment: "iOS recording microphone")
            internal static let microphone = NSLocalizedString("ios.settings.microphone", comment: "iOS recording microphone")
            internal static let microphoneBluetooth = NSLocalizedString("ios.settings.microphone_bluetooth", comment: "iOS recording microphone")
            internal static let microphoneBuiltIn = NSLocalizedString("ios.settings.microphone_builtin", comment: "iOS recording microphone")
            internal static let microphoneFooter = NSLocalizedString("ios.settings.microphone_footer", comment: "iOS recording microphone")
            internal static let voiceIsolation = NSLocalizedString("ios.settings.voice_isolation", comment: "iOS recording voice processing (trial)")
            internal static let voiceIsolationFooter = NSLocalizedString("ios.settings.voice_isolation_footer", comment: "iOS recording voice processing (trial)")
            internal static let heartRate = NSLocalizedString("ios.settings.heart_rate", comment: "iOS recording pulse (trial)")
            internal static let heartRateFooter = NSLocalizedString("ios.settings.heart_rate_footer", comment: "iOS recording pulse (trial)")
            internal static let noKeysForModels = NSLocalizedString("ios.settings.no_keys_for_models", comment: "iOS models and re-run")
            internal static let onDeviceModels = NSLocalizedString("ios.settings.on_device_models", comment: "iOS model picker section header")
            internal static let parakeetFooter = NSLocalizedString("ios.settings.parakeet_footer", comment: "iOS model picker: on-device Parakeet")
            internal static func useTypedModel(_ value: String) -> String {
                let format = NSLocalizedString("ios.settings.use_typed_model_fmt", comment: "iOS models and re-run")
                return String(format: format, locale: Locale.current, value)
            }
        }
        internal enum Reprocess {
            internal static let retranscribe = NSLocalizedString("ios.reprocess.retranscribe", comment: "iOS models and re-run")
            internal static let reanalyze = NSLocalizedString("ios.reprocess.reanalyze", comment: "iOS models and re-run")
            internal static let retranscribeOnDevice = NSLocalizedString("ios.reprocess.retranscribe_on_device", comment: "iOS: transcribe again on the phone with Parakeet")
            internal static func retranscribeCloud(_ model: String) -> String {
                let format = NSLocalizedString("ios.reprocess.retranscribe_cloud_fmt", comment: "iOS: transcribe again with the cloud model")
                return String(format: format, locale: Locale.current, model)
            }
            internal static let select = NSLocalizedString("ios.reprocess.select", comment: "iOS: enter note selection mode")
            internal static func selected(_ count: Int) -> String {
                let format = NSLocalizedString("ios.reprocess.selected_fmt", comment: "iOS: number of selected notes")
                return String(format: format, locale: Locale.current, count)
            }
            internal static let running = NSLocalizedString("ios.reprocess.running", comment: "iOS models and re-run")
            internal static let failedTitle = NSLocalizedString("ios.reprocess.failed_title", comment: "iOS models and re-run")
            internal static let missingGeminiKey = NSLocalizedString("ios.reprocess.missing_gemini_key", comment: "iOS models and re-run")
            internal static let notAudio = NSLocalizedString("ios.reprocess.not_audio", comment: "iOS models and re-run")
            internal static func transcriptionFailed(_ value: String) -> String {
                let format = NSLocalizedString("ios.reprocess.transcription_failed_fmt", comment: "iOS models and re-run")
                return String(format: format, locale: Locale.current, value)
            }
        }
        internal enum NewNote {
            internal static let title = NSLocalizedString("ios.new_note.title", comment: "Create text note action and editor title")
            internal static let placeholder = NSLocalizedString("ios.new_note.placeholder", comment: "Empty text note editor prompt")
            internal static let saveFailed = NSLocalizedString("ios.new_note.save_failed", comment: "Alert title when a text note cannot be saved")
            internal static let discardPrompt = NSLocalizedString("ios.new_note.discard_prompt", comment: "Confirmation before discarding a written entry")
            internal static let discard = NSLocalizedString("ios.new_note.discard", comment: "Discard written entry action")
        }

        internal enum Root {
            internal static let loading = NSLocalizedString("ios.root.loading", comment: "Loading indicator")
        }
        
        internal enum Recording {
            internal static let title = NSLocalizedString("ios.recording.title", comment: "Recording detail title")
            internal static let titlePhoto = NSLocalizedString("ios.recording.title_photo", comment: "Photo detail title")
            internal static let titleNote = NSLocalizedString("ios.recording.title_note", comment: "Text note detail title")
            internal static let titleDocument = NSLocalizedString("ios.recording.title_document", comment: "Document detail title")
            internal static let earlierText = NSLocalizedString("ios.recording.earlier_text", comment: "The note's text before its last change")
            internal static let changedElsewhere = NSLocalizedString("ios.recording.changed_elsewhere", comment: "Note edit refused: the note changed meanwhile")
            internal static let summary = NSLocalizedString("ios.recording.summary", comment: "Section header")
            internal static let text = NSLocalizedString("ios.recording.text", comment: "Text label")
            internal static let scannedDocument = NSLocalizedString("ios.recording.scanned_document", comment: "Default title for scans")
            internal static let device = NSLocalizedString("ios.recording.device", comment: "Detail label: which device created the recording")
            internal static let source = NSLocalizedString("ios.recording.source", comment: "Detail label: app, site or file a shared item came from")
            internal static let sourceDate = NSLocalizedString("ios.recording.source_date", comment: "Detail label: when the shared original was made")
            internal static let sourceVoiceMemos = NSLocalizedString("ios.recording.source_voice_memos", comment: "Name of Apple's Voice Memos app as a note source")
            internal static let note = NSLocalizedString("ios.recording.note", comment: "Note body section header")
            internal static let edit = NSLocalizedString("ios.recording.edit", comment: "Button")
            internal static let save = NSLocalizedString("ios.recording.save", comment: "Button")
            internal static let cancel = NSLocalizedString("ios.recording.cancel", comment: "Button")
            internal static let edited = NSLocalizedString("ios.recording.edited", comment: "Badge: note text manually edited")
            internal static let sources = NSLocalizedString("ios.recording.sources", comment: "Section header for source spoilers")
            internal static let sourceOCR = NSLocalizedString("ios.recording.source_ocr", comment: "Source row title: OCR text")
            internal static let sourceDocument = NSLocalizedString("ios.recording.source_document", comment: "Source row title: extracted document text")
            internal static let shareFile = NSLocalizedString("ios.recording.share_file", comment: "Button: share the source file")
        }
        
        internal enum Capture {
            internal static let done = NSLocalizedString("ios.capture.done", comment: "Button")
            internal static let switchMicrophone = NSLocalizedString("ios.capture.switch_microphone", comment: "Recording mic menu")
            internal static let microphoneHeadset = NSLocalizedString("ios.capture.microphone_headset", comment: "Recording mic menu item")
            internal static let microphoneModes = NSLocalizedString("ios.capture.microphone_modes", comment: "Recording mic menu item: system mic modes")

            internal static func input(_ name: String) -> String {
                let format = NSLocalizedString("ios.capture.input_fmt", comment: "Current recording input")
                return String(format: format, locale: Locale.current, name)
            }
            internal static func heartRate(_ bpm: Int) -> String {
                let format = NSLocalizedString("ios.capture.heart_rate_fmt", comment: "Pulse on the recording screen")
                return String(format: format, locale: Locale.current, bpm)
            }

            internal static let paste = NSLocalizedString("ios.capture.paste", comment: "Button")
            internal static let photo = NSLocalizedString("ios.capture.photo", comment: "Button")
            internal static let scanDocument = NSLocalizedString("ios.capture.scan_document", comment: "Attachment menu item")
            internal static let takePhoto = NSLocalizedString("ios.capture.take_photo", comment: "Attachment menu item")
            internal static let photosFromLibrary = NSLocalizedString("ios.capture.photos_from_library", comment: "Add menu item")
            internal static let file = NSLocalizedString("ios.capture.file", comment: "Add menu item")
            internal static let add = NSLocalizedString("ios.capture.add", comment: "The + button")
            internal static let record = NSLocalizedString("ios.capture.record", comment: "Record button")
            internal static let openRecording = NSLocalizedString("ios.capture.open_recording", comment: "Record button while a recording runs behind a closed screen")
            internal static let collapse = NSLocalizedString("ios.capture.collapse", comment: "Recording screen: close it, recording goes on")
            internal static let microphoneIPhoneShort = NSLocalizedString("ios.capture.microphone_iphone_short", comment: "Recording mic switch: iPhone position")
            internal static let stopAndSave = NSLocalizedString("ios.capture.stop_and_save", comment: "Recording toggle accessibility label")
            internal static let nextNote = NSLocalizedString("ios.capture.next_note", comment: "Recording screen: save and start the next note")
            internal static let nextNoteHint = NSLocalizedString("ios.capture.next_note_hint", comment: "Accessibility label of Another")
            internal static let stateSpeech = NSLocalizedString("ios.capture.state_speech", comment: "Recording toggle state")
            internal static let stateSound = NSLocalizedString("ios.capture.state_sound", comment: "Recording toggle state")
            internal static let stateQuiet = NSLocalizedString("ios.capture.state_quiet", comment: "Recording toggle state")
            internal static let airPodsSilent = NSLocalizedString("ios.capture.airpods_silent", comment: "Under the toggle: AirPods input delivers nothing")
            internal static let microphoneSilent = NSLocalizedString("ios.capture.microphone_silent", comment: "Under the toggle: input delivers nothing")

            internal static func addedInRow(_ count: Int) -> String {
                let format = NSLocalizedString("ios.capture.added_in_row_fmt", comment: "Photos in a row in the recording feed")
                return String(format: format, locale: Locale.current, count)
            }
        }

        internal enum Tabs {
            internal static let notes = NSLocalizedString("ios.tabs.notes", comment: "Root tab")
            internal static let document = NSLocalizedString("ios.tabs.document", comment: "Root tab")
            internal static let feed = NSLocalizedString("ios.tabs.feed", comment: "Root tab")
        }

        /// Screen 9, "Лента".
        internal enum Secretary {
            internal static let title = NSLocalizedString("ios.secretary.title", comment: "Secretary card and settings title")
            internal static let enable = NSLocalizedString("ios.secretary.enable", comment: "Settings switch")
            internal static let model = NSLocalizedString("ios.secretary.model", comment: "Settings picker")
            internal static let budget = NSLocalizedString("ios.secretary.budget", comment: "Settings picker: dollar ceiling of one pass")
            internal static let pasteKey = NSLocalizedString("ios.secretary.paste_key", comment: "Anthropic key field")
            internal static let settingsFooter = NSLocalizedString("ios.secretary.settings_footer", comment: "Settings footer")
            internal static let noWorkspace = NSLocalizedString("ios.secretary.no_workspace", comment: "Card: the Mac's copy has not arrived")
            internal static let needKey = NSLocalizedString("ios.secretary.need_key", comment: "Card: no Anthropic key")
            internal static let nothingWaiting = NSLocalizedString("ios.secretary.nothing_waiting", comment: "Card: no notes wait")
            internal static let marksUnreadable = NSLocalizedString("ios.secretary.marks_unreadable", comment: "Card: the marks on this phone are damaged")
            internal static let waitingUnknown = NSLocalizedString("ios.secretary.waiting_unknown", comment: "Card: the notes on this phone could not be counted")
            internal static let stateLost = NSLocalizedString("ios.secretary.state_lost", comment: "Card: the copy's state was damaged and the Mac's copy replaced it")
            internal static let run = NSLocalizedString("ios.secretary.run", comment: "Card button")
            internal static let running = NSLocalizedString("ios.secretary.running", comment: "Card: a pass is running")
            internal static let rejected = NSLocalizedString("ios.secretary.rejected", comment: "Card: the reply was refused")
            internal static let costUnknown = NSLocalizedString("ios.secretary.cost_unknown", comment: "Card: no price for the model")
            internal static let recordingFirst = NSLocalizedString("ios.secretary.recording_first", comment: "Card: refused while recording")
            internal static let privateMode = NSLocalizedString("ios.secretary.private_mode", comment: "Card: refused in private mode")
            internal static func waiting(_ notes: Int, _ kilobytes: Int) -> String {
                String(format: NSLocalizedString("ios.secretary.waiting", comment: "Card: notes and KB waiting"), notes, kilobytes)
            }
            internal static func runUpTo(_ dollars: String) -> String {
                String(format: NSLocalizedString("ios.secretary.run_up_to", comment: "Card button with an upper cost estimate"), dollars)
            }
            internal static func unsent(_ passes: Int) -> String {
                String(format: NSLocalizedString("ios.secretary.unsent", comment: "Card: passes the Mac has not installed"), passes)
            }
            internal static func dropped(_ passes: Int) -> String {
                String(format: NSLocalizedString("ios.secretary.dropped", comment: "Card: passes the Mac refused"), passes)
            }
            internal static func openThreads(_ count: Int) -> String {
                String(format: NSLocalizedString("ios.secretary.open_threads", comment: "Card: comments wait on the Mac"), count)
            }
            internal static func result(_ used: Int, _ reviewed: Int, _ unfinished: Int) -> String {
                String(format: NSLocalizedString("ios.secretary.result", comment: "Card: outcome of a pass"), used, reviewed, unfinished)
            }
            internal static func cost(_ dollars: String) -> String {
                String(format: NSLocalizedString("ios.secretary.cost", comment: "Card: cost of a pass"), dollars)
            }
        }
        internal enum Feed {
            internal static let questions = NSLocalizedString("ios.feed.questions", comment: "Feed section")
            internal static let changes = NSLocalizedString("ios.feed.changes", comment: "Feed section")
            internal static let markRead = NSLocalizedString("ios.feed.mark_read", comment: "Feed card button")
            internal static let was = NSLocalizedString("ios.feed.was", comment: "Feed card: show old text")
            internal static let added = NSLocalizedString("ios.feed.added", comment: "Feed card stripe")
            internal static let edited = NSLocalizedString("ios.feed.edited", comment: "Feed card stripe")
            internal static let recommended = NSLocalizedString("ios.feed.recommended", comment: "Option badge")
            internal static let undo = NSLocalizedString("ios.feed.undo", comment: "Toast button")
            internal static let empty = NSLocalizedString("ios.feed.empty", comment: "Empty feed")
            internal static let noDocument = NSLocalizedString("ios.feed.no_document", comment: "Empty feed")
            internal static func answered(_ number: Int) -> String {
                String(format: NSLocalizedString("ios.feed.answered", comment: "Toast"), number)
            }
        }

        /// Screen 10, the reply sheet.
        internal enum Reply {
            internal static let voice = NSLocalizedString("ios.reply.voice", comment: "Reply sheet button")
            internal static let saved = NSLocalizedString("ios.reply.saved", comment: "Toast")
            internal static func to(_ heading: String) -> String {
                String(format: NSLocalizedString("ios.reply.to", comment: "Capture line"), heading)
            }
            internal static func toQuestion(_ number: Int) -> String {
                String(format: NSLocalizedString("ios.reply.to_question", comment: "Capture line"), number)
            }
            internal static func reaction(_ key: String) -> String {
                NSLocalizedString("ios.reply.reaction.\(key)", comment: "Reaction label")
            }
        }

        internal enum Call {
            internal static let inCall = NSLocalizedString("ios.call.in_call", comment: "Call screen chip")
            internal static let noteSaved = NSLocalizedString("ios.call.note_saved", comment: "Call screen title")
            internal static let toNotes = NSLocalizedString("ios.call.to_notes", comment: "Call screen button")
            internal static let newNoteAfterCall = NSLocalizedString("ios.call.new_note_after_call", comment: "Call screen: restart planned")
            internal static let noNewNote = NSLocalizedString("ios.call.no_new_note", comment: "Call screen: restart declined")
            internal static let dontStart = NSLocalizedString("ios.call.dont_start", comment: "Call screen button")
            internal static let startAfterAll = NSLocalizedString("ios.call.start_after_all", comment: "Call screen button")
        }
        
        internal enum Chat {
            internal static let recording = NSLocalizedString("ios.chat.recording", comment: "Bubble title")
            internal static let transcription = NSLocalizedString("ios.chat.transcription", comment: "Bubble title")
            internal static let system = NSLocalizedString("ios.chat.system", comment: "Bubble title")
            internal static let location = NSLocalizedString("ios.chat.location", comment: "Placeholder")
            
            internal static func audioLabel(duration: String) -> String {
                let format = NSLocalizedString("ios.chat.audio_label_fmt", comment: "Audio message label")
                return String(format: format, locale: Locale.current, duration)
            }
            
            internal static func accessibilitySavedAt(time: String, isSaved: Bool) -> String {
                let key = isSaved ? "ios.chat.accessibility_saved_at_fmt" : "ios.chat.accessibility_saving_at_fmt"
                let format = NSLocalizedString(key, comment: "Accessibility label")
                return String(format: format, locale: Locale.current, time)
            }
        }
        
        internal enum Error {
            internal static let cameraUnavailable = NSLocalizedString("ios.error.camera_unavailable", comment: "Alert message")
            internal static let clipboardEmpty = NSLocalizedString("ios.error.clipboard_empty", comment: "Alert message")
            internal static let unsupportedFile = NSLocalizedString("ios.error.unsupported_file", comment: "Alert message")
            internal static let notSaved = NSLocalizedString("ios.error.not_saved", comment: "Alert message")
            internal static let savedLater = NSLocalizedString("ios.error.saved_later", comment: "Alert message")
            internal static let unavailable = NSLocalizedString("ios.error.unavailable", comment: "Alert title")
        }
        
        internal enum Success {
            internal static let recoveryComplete = NSLocalizedString("ios.success.recovery_complete", comment: "Alert title")
            
            internal static func recovered(count: Int) -> String {
                let format = NSLocalizedString("ios.success.recovered_fmt", comment: "Recovery message")
                return String(format: format, locale: Locale.current, count)
            }
        }
        
        internal enum SaveStatus {
            internal static let accessibilitySaving = NSLocalizedString("ios.save_status.accessibility_saving", comment: "Accessibility label")
            internal static let accessibilitySaved = NSLocalizedString("ios.save_status.accessibility_saved", comment: "Accessibility label")
        }
        
        internal enum List {
            internal static let emptyTitle = NSLocalizedString("ios.list.empty_title", comment: "Empty state title")
            internal static let emptyDescription = NSLocalizedString("ios.list.empty_description", comment: "Empty state description")
            internal static let searchPromptWithDocument = NSLocalizedString("ios.list.search_prompt_doc", comment: "Search field prompt: notes and the document")
            internal static let untranscribed = NSLocalizedString("ios.list.untranscribed", comment: "Row status: audio without a file run")
            internal static let cloudInCloud = NSLocalizedString("ios.list.cloud.in_cloud", comment: "Row glyph: the note reached iCloud")
            internal static let cloudWaiting = NSLocalizedString("ios.list.cloud.waiting", comment: "Row glyph: queued for iCloud, not uploaded yet")
            internal static let cloudFailed = NSLocalizedString("ios.list.cloud.failed", comment: "Row glyph: the upload to iCloud failed")
            internal static let cloudNotQueued = NSLocalizedString("ios.list.cloud.not_queued", comment: "Row glyph: never queued for iCloud")
            internal static func inDocument(_ count: Int) -> String {
                String(format: NSLocalizedString("ios.list.in_document_fmt", comment: "Section: document matches"), locale: Locale.current, count)
            }
            internal static func photosInRow(_ count: Int, _ range: String) -> String {
                String(format: NSLocalizedString("ios.list.photos_in_row_fmt", comment: "VoiceOver: photo run row"), locale: Locale.current, count, range)
            }
            internal static func pages(_ count: Int) -> String {
                String(format: NSLocalizedString("ios.list.pages_fmt", comment: "Scan page count on the preview square"), locale: Locale.current, count)
            }

            internal enum Filter {
            internal static let all = NSLocalizedString("ios.list.filter.all", comment: "Notes list kind filter")
            internal static let voice = NSLocalizedString("ios.list.filter.voice", comment: "Notes list kind filter")
            internal static let photo = NSLocalizedString("ios.list.filter.photo", comment: "Notes list kind filter")
            internal static let scan = NSLocalizedString("ios.list.filter.scan", comment: "Notes list kind filter")
            internal static let text = NSLocalizedString("ios.list.filter.text", comment: "Notes list kind filter")
            internal static let chat = NSLocalizedString("ios.list.filter.chat", comment: "Notes list kind filter")
            internal static let untranscribed = NSLocalizedString("ios.list.filter.untranscribed", comment: "Notes list kind filter")
            }
        }

        internal enum Status {
            internal static let title = NSLocalizedString("ios.status.title", comment: "Status sheet")
            internal static let iCloud = NSLocalizedString("ios.status.icloud", comment: "Status tile")
            internal static let synced = NSLocalizedString("ios.status.synced", comment: "Status tile detail")
            internal static let syncFailed = NSLocalizedString("ios.status.sync_failed", comment: "Status tile detail")
            internal static let notSyncedYet = NSLocalizedString("ios.status.not_synced_yet", comment: "Status tile detail")
            internal static let document = NSLocalizedString("ios.status.document", comment: "Status tile")
            internal static let documentFromMac = NSLocalizedString("ios.status.document_from_mac", comment: "Status tile detail")
            internal static let settings = NSLocalizedString("ios.status.settings", comment: "Status sheet section")
            internal static let modelsAndKeys = NSLocalizedString("ios.status.models_and_keys", comment: "Status sheet row")
            internal static let privateMode = NSLocalizedString("ios.status.private_mode", comment: "Status sheet")
            internal static let privateModeOn = NSLocalizedString("ios.status.private_mode_on", comment: "Private mode on")
            internal static let privateModeOff = NSLocalizedString("ios.status.private_mode_off", comment: "Private mode off")
            internal static func queueValue(_ count: Int, running: Bool) -> String {
                String(format: NSLocalizedString(running ? "ios.status.queue_running_fmt" : "ios.status.queue_waiting_fmt",
                                                 comment: "Queue tile"), locale: Locale.current, count)
            }
        }

        internal enum Trash {
            internal static let title = NSLocalizedString("ios.trash.title", comment: "Trash screen")
            internal static let restore = NSLocalizedString("ios.trash.restore", comment: "Trash: restore button")
            internal static let restored = NSLocalizedString("ios.trash.restored", comment: "Trash: toast")
            internal static let restoreFailed = NSLocalizedString("ios.trash.restore_failed", comment: "Trash: alert")
            internal static let show = NSLocalizedString("ios.trash.show", comment: "Trash: toast button")
            internal static let empty = NSLocalizedString("ios.trash.empty", comment: "Trash: empty")
            internal static let deletedToday = NSLocalizedString("ios.trash.deleted_today", comment: "Trash day header")
            internal static let deletedYesterday = NSLocalizedString("ios.trash.deleted_yesterday", comment: "Trash day header")
            internal static func deletedOn(_ day: String) -> String {
                String(format: NSLocalizedString("ios.trash.deleted_on_fmt", comment: "Trash day header"), locale: Locale.current, day)
            }
        }

        internal enum Note {
            internal static let versionsHint = NSLocalizedString("ios.note.versions_hint", comment: "Note: version line hint")
            internal static let versionLive = NSLocalizedString("ios.note.version_live", comment: "Note: version line, live text only")
            internal static let playFromHere = NSLocalizedString("ios.note.play_from_here", comment: "Note: turn hint")
            internal static let textOfNote = NSLocalizedString("ios.note.text_of_note", comment: "Note: version sheet title")
            internal static let transcribeOnIPhone = NSLocalizedString("ios.note.transcribe_on_iphone", comment: "Note: rerun")
            internal static let transcribeOnIPhoneDetail = NSLocalizedString("ios.note.transcribe_on_iphone_detail", comment: "Note: rerun detail")
            internal static let transcribeInCloud = NSLocalizedString("ios.note.transcribe_in_cloud", comment: "Note: rerun")
            internal static let nearby = NSLocalizedString("ios.note.nearby", comment: "Note: nearby section")
            internal static let about = NSLocalizedString("ios.note.about", comment: "Note: about section")
            internal static let place = NSLocalizedString("ios.note.place", comment: "Note: about row")
            internal static let added = NSLocalizedString("ios.note.added", comment: "Note: about row")
            internal static let microphone = NSLocalizedString("ios.note.microphone", comment: "Note: about row")
            internal static let scanView = NSLocalizedString("ios.note.scan_view", comment: "Scan: view picker")
            internal static let page = NSLocalizedString("ios.note.page", comment: "Scan: page view")
            internal static let text = NSLocalizedString("ios.note.text", comment: "Scan: text view")
            internal static func versionLine(_ name: String) -> String {
                String(format: NSLocalizedString("ios.note.version_line_fmt", comment: "Note: which text"), locale: Locale.current, name)
            }
            internal static func voiceDuration(_ duration: String) -> String {
                String(format: NSLocalizedString("ios.note.voice_duration_fmt", comment: "Note header"), locale: Locale.current, duration)
            }
            internal static func voice(_ number: Int) -> String {
                String(format: NSLocalizedString("ios.note.voice_fmt", comment: "Unnamed speaker"), locale: Locale.current, number)
            }
            internal static func transcribeInCloudDetail(_ model: String) -> String {
                String(format: NSLocalizedString("ios.note.transcribe_in_cloud_detail_fmt", comment: "Note: rerun detail"), locale: Locale.current, model)
            }
        }
        
        internal enum Day {
            internal static let today = NSLocalizedString("ios.day.today", comment: "Day separator: today")
            internal static let yesterday = NSLocalizedString("ios.day.yesterday", comment: "Day separator: yesterday")
        }
    }

    // MARK: - Private mode

    internal enum PrivateMode {
        internal static let transcriptionRefused = NSLocalizedString("private_mode.refused.transcription", comment: "HUD / placeholder")
    }
}
