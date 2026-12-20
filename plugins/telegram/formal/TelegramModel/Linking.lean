import SyrusModel.PlatformIdentityLinking

/-! `Telegram::PollUpdatesJob#handle_linking` always supplies `"telegram"`.
The core model proves freshness, single use and no rebinding; this wrapper
closes the platform-selection premise for Telegram. -/
namespace TelegramModel
namespace Linking

def telegram : Nat := 1
def handle (_token : SyrusModel.PlatformIdentityLinking.Token) :
    SyrusModel.PlatformIdentityLinking.Attempt := ⟨telegram⟩

theorem handle_uses_telegram (token) : (handle token).platform = telegram := by rfl

end Linking
end TelegramModel
