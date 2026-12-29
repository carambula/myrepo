import Foundation

/// MinAppKit - Shared design system tokens for min apps
///
/// This package provides design tokens (spacing, corner radius, opacity, affordance styles)
/// and the shared agent connection surface used by all min apps
/// (WatchedIt, PodLink, YourTube, Cyclismo, SpinMin, fit min).
///
/// ## Tokens Provided
/// - `MinSpacing`: Spacing scale and semantic spacing values
/// - `MinTypography`: Body sizes and line spacing for paragraph / description copy
/// - `MinCornerRadius`: Corner radius tokens for UI elements (follow `MinRadiusStyle`)
/// - `MinRadiusStyle`: Appearance setting that scales rounded corners
/// - `MinOpacity`: Opacity values for various states
/// - `MinAffordanceStyle`: Shared styling for buttons and interactive elements
/// - `minScrollPinnedChrome`: Shared title-mark / account scroll-pin + blur modifier
/// - `edgeSwipeToDismiss`: Omnidirectional edge-swipe dismiss for presented sheets
/// - `sheetHeroSource` / `sheetHeroDestination` / `sheetFromHero` / `sheetHeroOverlayContainer`: system zoom (App Store-style) from a key image into a sheet
///
/// ## Agent kit
/// - `AgentSettingsLink` / `AgentAccessView`: Settings entry and screen for connecting and revoking agents
/// - `AgentPairingModel`: the code, approve and revoke state machine behind that screen
/// - `AgentCloudConnectionClient`: `@MainActor` Min Cloud calls for pairing, listing, revoking and sign-in
/// - `MinCloudSignInView`: Min Cloud sign-in for apps without their own account screen
/// - `AgentJournal`: 7-day undo records and a redacted audit log for changes made through Shortcuts
/// - `MinSheetIconButton`: Icon-only close/done/add/send toolbar chrome for account and menu sheets
public enum MinAppKit {
    /// Current version of MinAppKit
    public static let version = "1.0.0"
}
