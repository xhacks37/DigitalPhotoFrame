# Photo Import — how it works

A plain-language guide to getting photos onto the frame and where they end up.
Everything here happens automatically — there is nothing to configure or click
on the frame itself. This file assumes **no Linux knowledge**.

## The 3-second version

1. Put a folder named exactly `pics` at the top level of any USB stick, with
   your photos inside it (sub-folders allowed).
2. Plug the stick into the frame. Within ~5 seconds everything in `pics/` is
   copied into the photo library.
3. You'll get a summary on screen (files copied, size, anything skipped) with
   an **OK** button — or you can just ignore it; the copy happens either way.

Existing photos are never overwritten, and the frame's own internal disk is
never touched by this feature — only removable USB sticks count.

## How a stick gets picked up

The server (`photo-frame.service`, running at boot) checks every few seconds:

- It looks under `/media` and `/run/media/<user>` for anything that is a **real,
  confirmed mount of a removable device** (USB stick or card reader).
- If the top level of that stick has a folder named exactly `pics`, an import
  starts. If there is no `pics` folder, the stick is silently ignored — put a
  drive without photos in and nothing happens, by design.

A few practical notes:

- **The name matters:** it must be `pics`, lowercase. `Pics`, `photos`, or a
  stick with files loose at the root level are all ignored.
- **Case is not negotiable but spelling is:** on Linux `PICS` ≠ `pics`.
- The stick must stay plugged in while the copy runs; pull it after the summary
  modal has appeared (or after the files have visibly stopped arriving).
- Only one stick imports at a time — if two are plugged in, the second waits
  its turn automatically.

## What happens during an import

Step by step:

1. Every file under `pics/` is collected recursively (sub-folders included,
   symlinked files skipped).
2. The frame checks how much free space the library disk has **before**
   copying anything. If the import would leave less than 500 MB free, nothing
   at all is copied and you get a "not enough space" warning instead.
3. Each file is copied to `/opt/photo-frame/photos`, keeping its sub-folder
   structure. A note on that: the `pics` folder itself does **not** appear in
   the library — its contents land at the top of `photos/`. So a stick laid out
   as:

   ```
   USBSTICK/
   └── pics/
       ├── beach.png
       └── holidays/christmas/1991/craig,erin/photo.jpg
   ```

   ends up in the library as:

   ```
   /opt/photo-frame/photos/
   ├── beach.png
   └── holidays/christmas/1991/craig,erin/photo.jpg
   ```

4. A summary event is stored: drive label, number of files, total size,
   renames, skips and warnings. The config page shows it as a modal; the same
   text is also written to the server log.
5. Any sub-folders with **commas** in their names are handled by the tag
   linker within ~2 seconds (see below).

### Safety rules during import

| Situation | What happens |
|---|---|
| A file's name already exists in the library | Nothing is overwritten — the incoming copy becomes `name_1.ext`, `name_2.ext`, … (up to `_999`) |
| Symbolic link | Skipped, counted in the summary |
| Illegal characters in a filename (`< > : " \| ? *` or control codes) | Skipped and counted — such names could never be shared back over Samba anyway |
| Copy error on an individual file | That one file is warned about; the rest still copy |
| Not enough free space | Whole import refused, clear warning event |

## Tag-drop folders — one photo, many folders

Some photos belong in more than one album ("beach **and** birthdays"). Instead
of making copies, name a folder with commas in it:

```
holidays/christmas/1991/craig,erin/photo.jpg
```

The tag linker then creates a folder for each tag and links the photo into all
of them — here `craig` and `erin` — deletes the original bundle folder, and
keeps exactly **one copy of the photo on disk**. Deleting a name from one
folder (even from a Windows PC over the network) never destroys the photo in
the other folders; it survives until the last reference is removed.

Rules the linker enforces:

- A directory only counts as a tag drop when its name contains a comma. Any
  folder without commas behaves like an ordinary album — nothing happens to
  it. (So `craig erin/photo.jpg` with a *space* instead of a comma is just a
  normal folder; the comma is what switches the magic on.)
- A space **inside** one of the comma-separated tags nests that tag deeper:
  `christmas 1999,craig` means a sub-folder `christmas/1999` plus a tag folder
  named `craig`, not a folder literally called "christmas 1999".
- Tag folder names may not contain `/`, `\`, leading dots, Windows-illegal
  characters or control codes. If any segment is invalid the whole directory is
  ignored (logged once) and its photos stay exactly where they are — nothing is
  ever lost by a naming mistake.
- Tags nest up to 8 levels deep.
- If a photo with the same name but *different* content already sits in one of
  the target folders, nothing is overwritten. The photo waits safely in its
  bundle folder until you clear the conflict — then linking resumes on its own.
- Non-image files inside tag-drop folders are ignored.
- Folders with commas in their names are plumbing: they never appear in the
  app's folder tree, playlist or filter UI.

Tag-drop folders work from USB imports too — a comma-named sub-folder arrives
via the stick and gets linked seconds later. They also work if you drop files
straight into the library over the network (Samba share `photos`); in that
case the linker simply waits until the file has finished arriving before it
links, so half-copied photos are never touched.

## Where things live on the frame

| Thing | Location |
|---|---|
| Photo library (what the app shows) | `/opt/photo-frame/photos/` |
| USB sticks as they mount | `/media/<stick>` or `/run/media/<user>/<stick>` |
| Import summaries (events) | Server memory — surfaced as modal + journal, not files on disk |

## Troubleshooting

**The stick didn't do anything.**
- Is the folder at the *top level* of the stick and named exactly `pics`
  (lowercase)?
- Is the stick still plugged in? The import starts only while it's connected.
- Is the service running? On the frame: `systemctl status photo-frame.service`
- Check the log for what it saw: `journalctl -u photo-frame.service -f` — look
  for lines starting `[usb-watcher]` (imports) or `[taglinker]` (tag folders).

**The modal said files were skipped.**
- *symlink(s)* — links pointing elsewhere on the stick; only real files copy.
- *illegal characters* — names containing `<>:"|?*`, control codes. These can't
  be shared back over Samba either, so renaming and re-importing is the fix.

**A photo appears in two folders but I only see it once.**
That's correct and intended — hard links mean one copy of the data with two
names. There are no duplicates to clean up.

**An import failed or timed out.**
Re-read the warning line in the modal or journal — it names the file, the
folder that couldn't be created, or the space problem. Fixes: free disk space,
rename the offending files, unplug other sticks, plug the stick back in (the
watcher retries automatically).

**Can I watch it happen?**
Yes — open `https://<frame-address>/` from any phone or laptop on the network.
Every new import shows up as a summary modal there with an **OK** button. If
you never open the page, events pile up server-side (capped at 50) but imports
still complete normally.
