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
   its own preference. Use the header button, arrows and Enter, then turn
   shortcuts back on.

## Automated checks

Run `E2E_FIREFOX=1 E2E_REQUIRE_WEBKIT=1 bin/test-e2e goto-shortcuts.spec.ts`
with the Playwright browsers and host libraries installed. Firefox requires
a separate `npx playwright install firefox` on the standard worker image.
The spec uses a fixture provider with gaps in its positions. It exercises
Chromium, WebKit and Playwright Firefox on Linux with synthetic keyboard
input. The component tests in `GoToFavorites.test.tsx` also supply shifted
symbols and digit characters for the same physical key. These checks leave
every native cell above untested.
