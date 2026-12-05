# Agent turn golden tests

`activity_golden_test.dart` captures the actual chat screen with three assistant
messages in one turn, two activity blocks, commentary, a final report, and one
aggregated usage line.

The bundled Roboto font is used only by these golden tests to make Vietnamese
text readable and rendering independent of installed system fonts. It is from
Google Fonts and distributed under the adjacent `OFL.txt` license. Production
fonts and app dependencies are unaffected.

- `agent_turn_closed.png`: both activity blocks closed.
- `agent_turn_expanded.png`: the first block shows its three steps.
- `agent_turn_step.png`: the read step shows its input and output.

Regenerate from `app/` with:

```sh
flutter test test/features/chat/activity_golden_test.dart --update-goldens
```
