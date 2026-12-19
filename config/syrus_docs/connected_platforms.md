# Connected platforms

Connect a Syrus user to a Telegram or Discord identity with a platform-specific
linking token that expires after 15 minutes and can be used only once. A token
issued for one platform cannot link an identity on another platform. If a
platform identity is already linked to a different Syrus user, linking is
refused; that user must disconnect it before another user generates and uses a
fresh token.

Linking for a platform is offered once its bot token has been connected as an
instance-owned connected account (**Admin → Connected accounts**); the Telegram
instructions show the bot's @handle, which Syrus reads from Telegram itself.

For implementation details, see `docs/engineering/architecture/connected_platforms.md`.
