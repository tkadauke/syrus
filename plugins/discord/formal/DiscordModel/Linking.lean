import SyrusModel.PlatformIdentityLinking

/-! `Discord::GatewayConnectionJob#handle_linking` always supplies `"discord"`.
The core model proves freshness, single use and no rebinding; this wrapper
closes the platform-selection premise for Discord. -/
namespace DiscordModel
namespace Linking

def discord : Nat := 2
def handle (_token : SyrusModel.PlatformIdentityLinking.Token) :
    SyrusModel.PlatformIdentityLinking.Attempt := ⟨discord⟩

theorem handle_uses_discord (token) : (handle token).platform = discord := by rfl

end Linking
end DiscordModel
