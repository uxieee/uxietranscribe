<p align="center"><img src="assets/icon.png" width="112" alt="uxietranscribe's icon"></p>

<h1 align="center">Talk. Your Mac types.</h1>

<p align="center">You talk a lot faster than you type. So press a key, say what you mean, and there it is, right where your cursor is. Emails, messages, notes, that long reply you've been putting off. It writes up your meetings too, and tells you who said what.</p>

<p align="center">Free. No account. Your voice never leaves your Mac.</p>

<h3 align="center"><a href="https://github.com/uxieee/uxietranscribe/releases/latest">Download uxietranscribe for Mac</a></h3>

<p align="center"><sub>Needs macOS 27 and Apple silicon</sub></p>

![Pressing fn, talking, and the words appearing in a note](assets/dictate.gif)

## Write as fast as you talk

Tap **fn**. Say it the way you'd say it to a person. Tap **fn** again, and your words are in the email, chat or document you already had open. Nothing to switch to, nothing to paste.

- **No more "um".** It drops the ums, the uhs and the little stumbles, like "the the".
- **Changed your mind?** Hit **Esc**. Nothing gets pasted, and your words are still saved, just in case.
- **Need it again?** Your last 3 texts are one click away in the menu bar.

<p align="center"><img src="assets/menu-bar.png" width="520" alt="The window in the menu bar with the last texts"></p>

## Be in the meeting, not in your notes

Click **Record meeting** and just listen. No bot joins your call, and nobody has to let anything in. Once it's over, your Mac writes the whole conversation down.

Missed something? Click the line and jump straight to that moment in the recording.

Slides worth keeping? Turn on **Record the screen in meetings** under Settings, Meetings, and what was on your screen plays along with the conversation. You choose what is filmed, a whole screen or one window, from the recording pill or the menu bar, before or during the meeting. Ask the others first.

Choosing one window narrows the picture, not the sound: everything your Mac plays is still recorded. The window's pop-ups and sheets are filmed with it. Minimise or hide it and the picture is black until it's back. Close it, or choose **Stop filming**, and the picture stays black until you choose something else. Some apps only hide a window you close: that counts as hidden, and it's filmed again if the app shows it again. The app never picks something else by itself.

![A meeting's text, and clicking a line to jump to that moment](assets/meeting.gif)

## Know who said what

"Speaker 2" isn't much help a week later. Give a voice a name once, and the app can recognise it in your next meeting. If it thinks it knows someone, it puts a question mark behind the name until you say yes.

Turn it on under Settings, Speakers.

![Clicking "Speaker 2" and typing a name](assets/names.gif)

> Let people know you're recording. It's good manners, and in many places it's the law.

## Read it instead of listening to it

A voice note. An interview. That hour-long video you don't want to sit through. Drop the file in and get the text, ready to copy or save. Want to know when something was said? Turn on **Times**. It works on meetings too.

Want the video with the words? Turn on **Keep the video with the transcript** while the file is being transcribed, or later on its page. The app keeps its own copy: it plays above the text, and clicking a line jumps to that moment. A sound recording can be kept the same way. The switch tells you the size first, and if there isn't room for it, you still get the text.

![A file dropped on the page and its text](assets/files.gif)

## Watch it back, with subtitles

A meeting with a video, or a file whose video you kept, shows what is said over the picture as it's said, with the speaker's name where there is one. A button on the picture turns these subtitles off and on. To fill your screen, click the other button or double-click the picture, and press **Esc** to come back. The video file isn't changed.

Texts you made with an older version have no subtitles until you choose **Transcribe again** in their three dots. For a file, that needs a kept copy of the video.

## Put it in folders

Make a folder for a client or a project, and it holds the meetings and the files that belong together. Drag them onto it, or choose **Move to folder** in their three dots. Right-click a folder to rename or delete it. Deleting a folder never deletes what was in it. Folders exist only in the app, so nothing on your Mac is moved.

## What you say stays with you

There's no server on the other end. Your voice is turned into text on your own Mac, and the sound of a dictation is never saved.

The app goes online for two things only: to download its speech models, and to see whether there's a new version. You can switch the second one off.

## Start talking

1. **[Download it](https://github.com/uxieee/uxietranscribe/releases/latest)** and drag it to Applications.
2. Open it. The first time, macOS will stop it, because this is a free app that isn't registered with Apple.
3. Go to **System Settings, Privacy & Security** and click **Open Anyway**.

Setup walks you through the rest. Then press **fn** and say something.

<p align="center"><img src="assets/open-anyway.png" width="560" alt="Where Open Anyway is"></p>

## What you need

- macOS 27
- A Mac with Apple silicon (M1 or newer)
- About 630 MB of free space for the speech model, plus room for the meetings you record and the videos you keep
- Internet for the first download of the model
- English: the app does not transcribe other languages

## Good to know

- The app sits in the menu bar at the top of the screen. It starts when you log in; you can turn that off under Settings, App.
- In Settings you can change the key, or switch to holding it while you talk.
- The switch for who said what is called **Tell speakers apart**. Turning it on downloads 22 MB once.
- The **Open Anyway** button is there for about an hour after macOS stops the app, and asks for your Mac password.
- Keep someone's voice under a name only if they are fine with it.

## Why it asks for permissions

- **Microphone**: to hear you while you dictate or record a meeting.
- **System & App Protection Override** (called Accessibility on older macOS): to notice your shortcut key and to paste the text. macOS shows a strong warning, because this permission lets an app control your Mac. Choose full access, then relaunch the app when it asks.
- **The Mac's sound**: asked the first time you record a meeting, to record the other people in the call.
- **Screen recording**: asked only if you turn on **Record the screen in meetings**. macOS lists it under Screen & System Audio Recording.

## What it stores, and where

Everything is in your Library folder, under `Application Support/uxietranscribe`.

- **Dictations**: the text of your last 5 only. Older ones are deleted. The sound of a dictation is never saved.
- **Totals**: how many words and minutes you have dictated, without any text.
- **Meetings**: the sound and the text, until you delete the meeting. Deleting removes both from your Mac. The sound is in the `Meetings` folder.
- **Screen recordings**: none unless you turn them on. Then every meeting you record also keeps a video, without sound, of what is chosen. Left alone, that's the display your pointer was on when the meeting started. A whole display takes in everything on it, notifications and other people included, but not this app's own windows. One window takes in that window with its pop-ups and sheets. The app remembers whether you filmed a screen or which app, never a window's title. It films that app again only when it has exactly one window open; otherwise nothing is filmed and the pill says **Choose**. While you dictate, the picture stands still, but what you wrote is in the video if it's still on your screen afterwards. The video lies with the meeting in the `Meetings` folder and stays until you delete the meeting. **Copy** and **Save** give you the text, not the video. An hour takes about half a gigabyte, at most about 1 GB.
- **Files**: the text, the name, where the file is, and its size and date. The app never changes your file, and copies it only if you ask it to.
- **Kept videos and recordings**: none unless you keep one. Each is a copy, as large as your file, in the `Videos` folder: a folder of its own for each file, and in it the copy under your file's name. Copying waits while a meeting records. The copy stays until you remove it on the file's page or delete the file's text. A copy that was changed outside the app isn't deleted with the text: it stays in `Videos`. Your own file is never moved, changed or deleted.
- **Names and voices**: if you name a speaker and leave **Remember voices** on, the app keeps the name and numbers that describe the voice, not the sound, in the `People` folder. You can forget people under Settings, Speakers.
- **Speech models**: in the `Models` folder.

If you use Time Machine, its backups include your texts, with the names you gave speakers in them, your file names and your folder names. They leave out the sound and screen recordings of meetings, the videos and recordings you kept with files, and the saved voices. So if you delete your own file, the app's copy may be the only one left, with no backup. A text you deleted can still be in an older backup.

Your settings are kept by macOS under `com.xanderroque.uxietranscribe`.

## Update

When there is a new version, the app says so. Click **Download**, get the new `.dmg`, quit uxietranscribe, and drag the new app onto Applications, replacing the old one. macOS stops the new version once too: click **Open Anyway** again. Your settings and history stay. The app never updates itself.

## Remove

1. Quit uxietranscribe.
2. Drag it from Applications to the Trash.
3. To remove what it stored, also delete the folder `Application Support/uxietranscribe` in your Library. In Finder, choose **Go**, **Go to Folder**, and type `~/Library/Application Support`. This deletes your history, meetings, voices and kept videos.
4. In System Settings, Privacy & Security, you can remove uxietranscribe from the permission lists.

## Licence

MIT, see [LICENSE](LICENSE). The app uses other people's work, listed in [NOTICES.md](NOTICES.md).
