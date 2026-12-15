# Publishing DocMate to the App Store

Everything needed to put DocMate on the App Store, in the order you'll need it.

## 0. Before you start (must have)

| Need | Status | Notes |
| --- | --- | --- |
| Paid Apple Developer Program membership | Ready | Published through a friend's paid team (Individual account). On that team you are **App Manager**: you fill in App Store Connect and submit; the account holder archives and uploads the build. |
| App record in App Store Connect | Ready | Created with Bundle ID `com.gowtham.docmate`. |
| App icon (1024 × 1024 PNG, no transparency, no rounded corners) | Ready | Light, dark and tinted versions in `Resources/Assets.xcassets/AppIcon.appiconset`. |
| Privacy manifest (`PrivacyInfo.xcprivacy`) | Ready | `AIDocumentAssistantOffline/PrivacyInfo.xcprivacy`. The app reads a file's size with `FileManager.attributesOfItem` (LocalDocumentStore). This is a "required reason" API: declare *File timestamp APIs*, reason **C617.1** (files inside the app's own container). |
| Export compliance key | Ready | `ITSAppUsesNonExemptEncryption = NO` is set in the build settings. The app uses no encryption of its own. |
| Privacy policy URL (public web page) | Ready | https://github.com/Kowshi1101/AI-Document-Assistant-Offline/blob/main/docs/PRIVACY.md |
| Support URL (public web page) | Ready | The GitHub repo page or its Issues page works. |
| Screenshots | **Missing** | See section 4. |

## 1. "New App" form

| Field | Value |
| --- | --- |
| Platforms | iOS only |
| Name (max 30) | `DocMate - Offline PDF AI` (24). If taken, try `DocMate: Ask Your PDFs` or `DocMate Offline`. Must be unique on the App Store. |
| Primary Language | English (U.S.) |
| Bundle ID | `com.gowtham.docmate`. The project uses it for **Release** builds (what Archive makes). **Debug** builds keep `kowshimani.DocAIOffline`, so the app can still run on a personal iPhone with a free team. |
| SKU | `DOCMATE-IOS-001` (your own code; never shown to users) |
| User Access | Full Access |

## 2. App information

| Field | Value |
| --- | --- |
| Subtitle (max 30) | `Ask your PDFs, fully offline` (28) |
| Primary category | Productivity |
| Secondary category | Education |
| Price | Free |
| Content rights | No third-party content |
| Age rating | Answer "None" to every content question. Expected result: 4+. |
| Copyright | `2026 KowshiMani K` |
| Support URL | https://github.com/Kowshi1101/AI-Document-Assistant-Offline/issues |
| Privacy Policy URL | The public link to PRIVACY.md (or a web page with the same text) |
| EU trader status (DSA) | Declare it, or leave the EU out of availability |

### Promotional text (max 170)

> Ask questions about any PDF and get answers with the exact page they came from. Everything runs on your iPhone: no internet, no account, no uploads.

### Description (max 4000)

> DocMate reads your PDFs and answers your questions about them, right on your iPhone. Nothing is uploaded and no internet is needed.
>
> ASK ANYTHING ABOUT YOUR PDF
> • Type or speak a question and get a short answer.
> • Every answer shows the exact quote and page number, so you can check it yourself.
> • If the PDF doesn't say, DocMate tells you instead of guessing.
>
> MADE FOR STUDY AND READING
> • Summaries of a topic across the whole PDF.
> • Practice questions to test yourself.
> • Story questions: who is the hero or villain, how the story starts and ends, and its moral.
> • Look up rows and values in tables.
>
> PRIVATE AND OFFLINE
> • PDFs, questions and answers stay on your iPhone.
> • Works in Airplane Mode.
> • Speech to text runs on the device. Your voice is not sent anywhere.
> • No account, no ads, no tracking.
>
> SCANNED PDFS TOO
> • Pages that are images are read with on-device text recognition.
>
> REQUIREMENTS
> Written answers use Apple Intelligence on supported devices (iPhone 15 Pro or later, iPad and Mac with M1 or later) with Apple Intelligence turned on. On other devices DocMate still finds and quotes the matching sentences from your PDF.

### Keywords (max 100, comma-separated, no spaces)

```
pdf,offline,ai,ask,reader,study,notes,summary,quiz,document,chat,voice,search,private,book,scan
```

(95 characters. Don't repeat words that are already in the name or subtitle.)

## 3. App Privacy ("nutrition label")

Choose **Data Not Collected**. This is true because:
- PDFs, text, questions and history are stored only in the app's own folder on the device.
- The AI model runs on the device (Apple Foundation Models).
- Speech recognition is forced to run on the device (`requiresOnDeviceRecognition`).
- The app has no server, analytics, ads or third-party SDKs. It only checks whether the network is on, to show the offline status.

## 4. Screenshots

The app supports iPhone and iPad (`TARGETED_DEVICE_FAMILY = 1,2`), so both are required:

| Device | Size (portrait) | Count |
| --- | --- | --- |
| iPhone 6.9" (iPhone 17 Pro Max simulator) | 1320 × 2868 | 3–10 |
| iPad 13" (iPad Pro 13-inch simulator) | 2064 × 2752 | 3–10 |

To skip iPad screenshots, make the app iPhone-only (`TARGETED_DEVICE_FAMILY = 1`).

Suggested shots: home with PDFs, an answer with references, a story answer (hero/villain), the mic listening, practice questions. Use your own sample PDFs, never real personal documents.

## 5. App Review notes

> DocMate needs no login. To test: tap +, pick any PDF, open it, type or speak a question (for example "What is this document about?") and tap Ask On-Device AI. Written answers use Apple Intelligence (Foundation Models) on supported devices; on other devices the app answers with exact quotes from the PDF. The app works fully offline and sends no data off the device. Microphone and Speech Recognition are only used when the user taps the mic button.

Attach one sample PDF in the review notes if possible.

## 6. Upload the build

1. Set the Team in Xcode to the paid team (Signing & Capabilities).
2. Set version `1.0` and build `1` (raise the build number for each upload).
3. Choose "Any iOS Device (arm64)", then Product › Archive.
4. In Organizer: Distribute App › App Store Connect › Upload.
5. Wait for the build to finish processing, then select it on the version page and Submit for Review.

## Common rejection reasons to avoid

- Placeholder or unfinished screens (guideline 2.1).
- Description promising features that need Apple Intelligence without saying so (2.3).
- Crash when the mic is denied, or with no PDFs (2.1). Test both.
- Missing privacy policy or wrong privacy label (5.1).
