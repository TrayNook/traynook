# Translating TrayNook

The app ships in US English. SwiftUI and AppKit both use
[Localizable.strings](Sources/TrayNook/Resources/en.lproj/Localizable.strings).
The [website](website/README.md) has its own translations.

## Add a language

1. Under `Sources/TrayNook/Resources/`, copy `en.lproj` to a directory named
   for the locale, such as `fr.lproj`. For an existing language, edit its
   `Localizable.strings` directly.
2. Keep the English keys. Translate each value as a complete message and
   preserve the types and number of format placeholders such as `%@` and `%d`.
   Use positional placeholders if your language needs a different order.
3. Keep TrayNook, bundle identifiers, filenames and keyboard symbols unchanged.
   Use native macOS terminology for controls, settings and permissions.
4. Preserve the distinction between checking for updates, downloading a signed
   archive and approving installation with **Install & Relaunch**. Explain
   which information stays local and when the app contacts GitHub.

## Verify the translation

Follow the [development guide](docs/DEVELOPMENT.md#build-and-run) to run tests
and build TrayNook Dev. Select the language for the app in **System Settings →
General → Language & Region**, then reopen the app.

- Check Layout, Permissions, General, the tray menu and dropdown. Try long
  app names, narrow windows, keyboard navigation and recovery messages.
- For right-to-left languages, check menu alignment, drag destinations, arrow
  keys, focus order and mixed text with English app names and numbers. Use
  Xcode's right-to-left pseudolanguage to catch layout issues.
- Include the locale, checks performed and any unverified states in the pull
  request. A native speaker's review is especially useful for permission text.
