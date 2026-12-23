# OneMotion 1.6.0 (10) · 个人设备版

仅限本机个人使用。内含已核验的 Curry v3 单次参考和 FP16 Core ML 姿态模型。请勿转发本目录。
训练原片、训练索引和 Health 数据均未打入应用。对外分享仅使用相邻的 iOS 目录。

解压 OneMotion-Private-Xcode.zip，打开 OneMotion.xcodeproj。使用支持 HealthKit 的开发团队、应用标识与签名配置。
未签名 IPA 为 arm64 设备构建，无法直接安装。受管理设备还需符合组织的应用安装策略。
启动后在 Settings → Offline review 核对模型和参考片。无需设置服务器地址。

## Run on your iPhone

1. Unzip the project on a Mac. Open **OneMotion.xcodeproj** in Xcode 27.2. Use an iPhone with iOS 26 or later.
2. Select the **OneMotion** target and **Signing & Capabilities**. Use a team and profile with HealthKit enabled, select automatic signing and choose an available bundle identifier. A managed phone may also require administrator approval.
3. Connect your iPhone, select it as the destination and press **Run**. Follow the device prompts if Developer Mode is required.
4. Select a drill under **Record a drill** and choose **Record or import**. Choose **Detail**, **Balanced** or **Compact** before starting. Mount the phone, allow camera access and keep the hoop and the full flight in frame. Tap the rim badge to adjust its width and tap the center of the hoop if needed.
5. Tap the red button and allow adding videos to Photos. You can switch screens while recording. Tap stop on either screen. With **Analyze when unfolded** enabled, opening a completed drill brings up the summary. Use **Review here** for manual review. The separate **Finish live drill on open** setting is off by default.
6. In **Workout Studio → Summary**, choose All, 2PT or 3PT. Compare FG%, the best run, 50 and 100 shot estimates and Shooting Gauge. Tap a timing band to review those shots. In **Shots → Batch mark**, select multiple attempts to correct their ranges. Use **Compare days** for a daily review. Tap the excluded count to check unresolved calls in **Shots**. Open **Court → Map court** to mark the four corners of the lane for position estimates, or tap a pin in the log to place a shot manually. Tap a shot to replay it and **Rim contact** to check the call. Use the pencil to correct results and **+** in the full recording for missed detections.
7. Under **Shots → Shooting splits**, tap a 10-minute bar to filter the log and map. Open a shot and choose **Analyze on iPhone** then expand **Body, hands & evidence**. Tap **Release** to go to the estimated frame. Set the shooting hand in **Hands**, then step through the original frames. **Self-check** means the app needs you to review that detail. Use a level side view for hip timing and a closer front view for fingers.
8. Use the clock on the home screen to retry pending saves and reopen drills. For future replays, keep the unedited original and select it in Photos when prompted.

Use **Summary → Rolling FG%** to choose a rolling window of 5, 10, 20 or 50 attempts. Swipe the timeline to select a window. Pace includes rest. **Compare heart rate** is optional. Confirm the original start time of the unedited movie. The app reads nearby heart rates in Health, including synced Watch samples. Readings stay on this screen. Missing readings stay blank.

In **Reels**, tied best streaks appear separately. Choose a highlight, preview the silent cut and save or share it. Check the original calls first. Under **Form details**, **Check remaining shots on iPhone** processes the drill one shot at a time. Keep review open.

Choose **Compare days** in Workouts or a drill summary. Select two training dates and optionally limit both to one drill. The chart shows up to 30 recent training days plus your selections. FG% excludes unresolved shots. Streaks end with each recording. The change in percentage points is the right day minus the left.

Open a shot and choose **Analyze on iPhone**. The **Shooting gauge** compares the time from wrist lift to estimated release with a target. Tap the target to adjust it. Personal mode uses up to 30 measured makes in earlier sessions of the same drill. Single shot uses earlier drills together. With fewer than five makes, the adjustable practice target applies, initially 400 ms. Green is within 50 ms, yellow is 51–100 ms away and red is farther away. A missing measurement stays blank. These are practice settings, independent of scoring and Curry's playback speed.

Choose **3D form · 360°** to rotate the estimated pose. Drag to turn, pinch to zoom and scrub or step through the detected frames. The view centers the hips. Double rings mark the wrists and ankles. The side switch changes the highlighted elbow and knee angle estimates without changing your shooting hand. The body outline is illustrative. The close-up shows the original image with 2D hand points and direction arrows when detected. Tap the image to enlarge it. If a frame has hand landmarks, use the link under Hands to jump to it. A single camera cannot verify hidden joints, palm depth or finger placement. If the model fails, check the original and try a brighter recording showing one full player.

For **Vertical** in cm and **Release speed** in m/s, use a tripod and confirm the rim and four lane corners in **Map court**. In **3D form**, tap the ruler and enter your height and the rim height in centimeters. Check the default 305 cm against your court. The app remembers the values on this device. Vertical estimates peak ankle rise. A missing value means the observations or the camera geometry were insufficient. A standalone clip without a mapped court can still show the image angle.

Try **Ask OneMotion** with “What is my best drill this week?” then “上周呢？” The app calculates percentages from resolved shots in saved drills. With Apple Intelligence available, the on-device language model can also interpret questions and suggest a cue. Otherwise supported questions use local stats. Compare any coaching suggestions with the original footage.

Live recording stops at 120 minutes. For the full session, allow about 4 GB free at the default Detail setting. This covers a possible H.264 fallback and the Photos copy. HEVC targets roughly 990 MB for Detail, 612 MB for Balanced and 432 MB for Compact over two hours. Actual sizes vary. Keep OneMotion in the foreground. Loss of camera input, low storage or critical heat may end recording early. The app tracks attempts as you shoot so you can see statistics while Photos is saving. Allow the save to finish before leaving. A full two-hour run has been tested with accelerated video on a Mac. Camera, battery and thermal endurance still need testing on a physical Duo.

Recordings are silent. Live graphics and replay paths stay in OneMotion. Photos receives the compressed, unobstructed movie. Automatic tracking works best with one orange ball, a red or orange rim and visible white lines. Check the shot log before using the numbers. Unresolved calls are excluded from FG%. Use a clip stored on the phone for offline review. A Photos item stored only in iCloud needs to download first.

**Single shot** analyzes a clip locally when you unfold or tap **Analyze on iPhone**. Check **Settings → Offline review** for installed capabilities. For an optional scored comparison, configure your own OneMotion server in Settings, choose **Compare on server** and confirm **Send clip**. During workout review this sends one silent excerpt. In Single shot it sends the full selected clip, including any imported audio. The server supplies the scored reference and web report.

