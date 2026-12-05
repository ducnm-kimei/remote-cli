# Session and picker previews

The widget goldens use a 390 × 844 logical pixel viewport, with a 47 pt top
safe area and a 34 pt home indicator area. They reuse the checked-in Roboto
font from `test/features/chat/goldens`.

- `new_session_keyboard.png`: the real Session mới sheet, after focusing and
  typing into the first message. The bottom 336 pt is a labelled placeholder
  for the OS keyboard; the test sets `viewInsets.bottom = 336` and checks the
  entire input rectangle and the fixed Create action above it.
- `../../chat/goldens/picker_60_models.png`: the start of a lazy list of 60
  models, showing search, provider grouping, long names/ids and selection.
- `../../chat/goldens/picker_search.png`: the same picker filtered by a model
  name, ignoring case.

Run from `app`:

```sh
flutter test test/features/chat/model_picker_test.dart test/features/lanes/new_session_sheet_test.dart
```

Add `--update-goldens` to regenerate the PNGs after an intentional visual change.
