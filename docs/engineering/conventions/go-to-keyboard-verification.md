# Go to… keyboard verification

Ctrl+Shift+1 through Ctrl+Shift+9 is provisional. Syrus uses the physical
number row because Shift changes the reported character across layouts.
Browser automation cannot establish which combinations reach a web page
through a native browser, OS, input method or assistive technology.

## Native verification matrix

Each untested cell covers US English QWERTY, German QWERTZ and French AZERTY
on a physical keyboard. Record the OS build, browser version, layout, any
reserved positions and the result for each combination when testing.

| Native browser | macOS | Windows | Linux | iPadOS with hardware keyboard |
| --- | --- | --- | --- | --- |
| Safari | Untested | N/A | N/A | Untested |
| Chrome | Untested | Untested | Untested | Untested |
| Firefox | Untested | Untested | Untested | Untested |

1. Save ten destinations. Check all nine number-row combinations from the
   dashboard, a repository, an authorized admin page and a Chat outside the
   composer. Repeat in the focused Go to field and on a tab. Check the
   displayed hints and confirm each press opens only its assigned page.
2. Filter and rank the results. Verify the same numbers. Reorder favorites,
   then revoke access to one or disable its provider. Its number should do
   nothing. Verify the next favorite keeps its number. Change the order on
   another device before pressing a shortcut and check that a replacement
   never opens unexpectedly.
3. Check normal typing, IME composition, held keys, Ctrl+Shift+0, keypad
   digits, Cmd+digits, editor and terminal shortcuts, other dialogs and
   screen reader commands. Verify sidebar Search with / and Cmd/Ctrl+K.
   Record any browser or OS command that intercepts a combination.
4. Disable shortcuts in the footer. Reload on another device with the same
   account and check both G and the numbers. Another account should retain
   its own preference. Use the Go to… button, arrows and Enter, then turn
   shortcuts back on.

## Automated checks

Run the seeded browser matrix with the same engines as CI.

```sh
E2E_ISOLATE=1 E2E_REQUIRE_WEBKIT=1 bin/test-e2e goto-catalog.spec.ts goto-shortcuts.spec.ts global_search.spec.ts
```

The catalog spec uses the signed-in popup in Chromium and WebKit. It checks
keyboard editing, reload, focus, composition events, live announcements,
shortcut verification and delayed responses. The shortcuts spec supplies a
fixture with gaps. The Global Search plugin exercises its own indexed Chat
and Epic fixtures in Chromium. To add Playwright Firefox to the core checks,
install it with `npx playwright install firefox` and set `E2E_FIREFOX=1`.

The shared request examples in `spec/support/shared_examples/navigation_provider.rb`
exercise discovery, saving, fresh bootstrap, disablement and restoration.
Each plugin supplies its viewer, query, record identity and canonical route
in its request spec. Run that spec with `-e 'rechecks a saved destination'`
to isolate its round trip. Run
`bundle exec rspec spec/requests/api/v1/app/navigation_matrix_spec.rb` for
mixed permissions, history, reserved slots and folder query budgets.

Browser automation sends synthetic keys. The component tests in
`GoToFavorites.test.tsx` also supply shifted symbols and digit characters for
the same physical key. Keep the native matrix above separate. When testing
with a screen reader, confirm the dialog name, selected option, result count,
partial failures and reorder announcement, then check where focus returns
after Escape. Record any conflict with the screen reader's own commands.
