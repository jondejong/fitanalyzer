# FitAnalyzer

A Mac app for looking at `.fit` activity files — the format written by Garmin watches, Zwift and most other fitness devices and apps. Open a file to see its summary, route and charts, then cut the activity into your own laps to compare intervals. You can also remove stopped time, and save the result as a new `.fit` file or post it to Strava.

The files you open are never modified; edits are only written to new files you export. The app talks to the internet only for map tiles from Apple Maps and, if you connect your account, to read your own activities from Strava and upload the ones you choose.

## Requirements

- macOS 15 or later
- Xcode 16 or later to build

There are no third-party dependencies; the FIT decoder is part of the app.

## Building and running

```bash
open FitAnalyzer.xcodeproj
```

Then press Run (⌘R) in Xcode. The app is signed to run locally, so no developer account is needed.

## Tests

Press ⌘U in Xcode, or run:

```bash
xcodebuild test -project FitAnalyzer.xcodeproj -scheme FitAnalyzer -destination 'platform=macOS'
```

The tests in `FitAnalyzerTests/` cover reading and writing FIT files, the lap math, removing stopped time, and the Strava connection. GitHub Actions builds the app and runs them on every pull request.

## Opening activities

Any of these work:

- **File › Open…** (⌘O), or the **+** button in the toolbar
- Drag one or more `.fit` files onto the window
- In Finder, right-click a `.fit` file and choose **Open With › FitAnalyzer**

Every opened activity is listed in the sidebar. Click one to view it; right-click it and choose **Remove** to close it. Activities are not kept between launches, but the laps you define for them, and your choice about stopped time, are.

The **Metric / Imperial** switch in the toolbar changes units everywhere. Runs, walks and hikes show pace; other sports show speed.

## Importing from Strava

FitAnalyzer can import activities straight from your Strava account. Strava's API provides the recorded data (GPS, pace, heart rate, cadence, power and laps), not the original `.fit` file, so an imported activity can differ slightly from its file: moving time is based on Strava's moving / not moving flag rather than the watch's timer stops. When you want the real file, click **View on Strava** and choose **Export Original** on the activity's page, then open the download as usual.

### One-time setup

Strava requires every app to have its own API key, and creating one needs a Strava subscription.

1. On Strava's website, open [API settings](https://www.strava.com/settings/api). If you already have an application there, use it: Strava shows your existing one instead of offering to create another. Otherwise create one; any name (without "Strava" in it) and website will do.
2. Leave **Authorization Callback Domain** as it is. Strava always accepts `localhost`, which is what FitAnalyzer uses, so an existing application keeps working for whatever else uses it. For a new application, enter `localhost`.
3. In FitAnalyzer, open **Settings** (⌘,), paste the **Client ID** and **Client Secret**, and click **Save Key**.
4. Click **Connect with Strava**, sign in on Strava's page and approve access. FitAnalyzer never sees your password and asks only to read your activities. Permission to upload is requested separately, the first time you upload.

The key and sign-in are stored only in your Mac's Keychain. They are never written to the app's preferences or to this repository, so there is no key file to keep out of git. macOS may ask for permission to use the Keychain item, particularly after rebuilding the app in Xcode.

**Disconnect** withdraws the app's access on Strava and deletes the sign-in; **Remove Key** also deletes the client ID and secret.

### Importing

Choose **File › Import from Strava…** (⇧⌘I) or the toolbar button, select one or more activities and click **Import**. **Load More** shows older activities. Imported activities appear in the sidebar like opened files, and laps you define for them come back when you import the same activity again. Laps are not shared between an imported activity and its `.fit` file.

Strava allows about 100 requests every 15 minutes and 1,000 a day; each import uses three.

## Removing stopped time

The **Stopped Time** menu (scissors) in the toolbar shows how much time each choice would remove:

- **Remove at the End** cuts everything after you last moved, such as forgetting to stop the watch.
- **Remove Everywhere** also takes out stops along the way and closes the gaps, so everything after a stop moves earlier and elapsed time equals moving time.
- **Keep Everything** goes back to the original.

Stopped time means pauses, plus standing still (slower than 0.3 m/s) for 10 seconds or more while the timer was running. For swims, and activities without distance, only pauses count. Distances don't change, so your laps stay in place. The choice applies to both tabs, exports and uploads, and is remembered for each file.

## Exporting

**File › Export as FIT…** (⌘E) saves the activity as shown, with stopped time removed and the laps from the Intervals tab in the current unit. If you haven't made any there, the recorded laps are used.

Points recorded in the original file keep everything they held, including measurements this app doesn't show, such as temperature. Device information is kept too. Laps and totals are written afresh, and other summaries in the original, such as time in heart rate zones, are left out because they would no longer match. Activities imported from Strava contain only what Strava provides.

## Uploading to Strava

**File › Upload to Strava…** (⇧⌘U) posts the activity as shown. The first time, Strava asks you to allow uploads.

Strava doesn't let apps change the recorded data of an existing activity, or delete one, so an upload always creates a new activity. If the original is on Strava, the upload is refused as a duplicate until you delete the original there. Deleting it also removes its kudos, comments and photos and can't be undone, so export a `.fit` file first.

## Overview tab

- **Summary** — distance, moving and elapsed time, pace or speed, elevation gain and loss, heart rate, power, cadence and calories. Only values the file actually contains are shown.
- **Route map** — shown when the file has GPS data. Treadmill and other indoor activities have no map.
- **Charts** — pace or speed, heart rate, power, cadence and elevation, plotted against time or distance. A chart is left out if the file has no data for it.
- **Laps** — the laps recorded by the device, when there is more than one.

## Intervals tab

The Intervals tab lets you define your own laps, independent of what the device recorded. Laps are saved on your Mac and come back whenever you open the same file again, even if it has been moved or renamed. They are kept in the app's preferences and never written to the `.fit` file. Removing an activity from the sidebar keeps its laps; to delete them, use **Start Over**.

### Creating laps

Choose **Create Laps** and pick a distance: every 0.25, 0.5, 1 or 5 miles, or in metric every 0.5, 1, 2, 5 or 10 km. You can also start from **Laps Recorded in File**. Choosing again replaces the current laps.

Metric and imperial laps are kept separately, since round distances in one unit aren't round in the other. Switching units shows the laps you made in that unit, if any, and switching back brings the others back unchanged.

### The lap table

Each lap shows distance, time, cumulative time, cumulative average pace (the average pace of the whole activity up to the end of that lap), average pace, average speed, max pace, max speed, and average, max and min heart rate. Times exclude pauses.

- **Change a lap's distance** — double-click its distance, type a new value and press Return. Later laps keep their lengths and shift along; the final lap takes up whatever distance is left.
- **Combine laps** — select two or more rows and click **Combine** (⌘J), or right-click the selection. Everything from the first to the last selected lap becomes one lap.
- **Show or hide columns** — click **Columns** and tick the ones you want. The choice is remembered.
- **Reorder columns** — drag a column's header left or right. The order is remembered between launches; **Columns › Reset Order** puts it back to the default.
- **Start Over** — removes all laps made in the current unit, leaving one lap covering the whole activity.

For example, to analyse a workout of half-mile intervals with quarter-mile recoveries: create laps every 0.25 mi, set the first lap's distance to your warm-up, then combine each pair of quarter-miles that makes up an interval.

### Lap charts

- **Pace (or speed) by lap** — one bar per lap, as wide as the lap's distance, so recoveries and intervals keep their real proportions. Bar height is the average; the line above each bar is the lap's best. Laps faster than the overall average are blue, slower ones teal.
- **Heart rate by lap** — a shaded bar from each lap's minimum to maximum, with a line at the average.

Selecting rows in the table highlights those laps in both charts.

## Project layout

| File | Purpose |
|---|---|
| `FitAnalyzer/FitDecoder.swift` | Decodes the FIT binary format into messages |
| `FitAnalyzer/Activity.swift` | Builds an activity (samples, laps, summary) from decoded messages |
| `FitAnalyzer/StoppedTime.swift` | Finds and removes pauses and standing time |
| `FitAnalyzer/FitEncoder.swift`, `FitFile.swift` | Writes an edited activity as a new FIT file |
| `FitAnalyzer/Intervals.swift` | Cuts an activity into laps at arbitrary distances |
| `FitAnalyzer/SavedLaps.swift` | Keeps user-defined laps and stopped-time choices between launches |
| `FitAnalyzer/SecretStore.swift` | Keychain storage for the Strava key and sign-in |
| `FitAnalyzer/StravaAPI.swift` | Strava's addresses, sign-in exchange and error handling |
| `FitAnalyzer/StravaAccount.swift` | The connected account: tokens, refresh, reading and uploading activities |
| `FitAnalyzer/StravaActivity.swift` | Builds an activity from Strava's data |
| `FitAnalyzer/StravaSettingsView.swift`, `StravaImportView.swift` | Settings window and import sheet |
| `FitAnalyzer/StravaUploadView.swift` | Upload sheet |
| `FitAnalyzer/ContentView.swift` | Window, sidebar and file opening |
| `FitAnalyzer/ActivityDetailView.swift` | Overview tab |
| `FitAnalyzer/IntervalsView.swift`, `IntervalCharts.swift` | Intervals tab |
| `FitAnalyzer/Units.swift` | Unit conversion and formatting |
| `FitAnalyzerTests/` | Unit tests |

Sample `.fit` files for local testing go in `test-data/`, which is ignored by git because activity files usually contain personal GPS tracks.
