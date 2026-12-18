// SocialFeature — Profile, pairs, reflections, share cards, and safety. Gifts and referrals
// were removed from iOS under OD-11.
//
// Key entry points:
//   ProfileView             — own-profile tab (display name, avatar, tier, stats, cosmetics, badges)
//   PublicProfileView       — read-only partner profile (with block/report menu, P7.7), opened
//                             from pair detail; draws initials, never cosmetics (CL-115)
//   PairsView               — reading partners list (invite, accept, nudge, unpair)
//   PairDetailView          — partner progress + nudge/unpair actions
//   InvitePairView          — generate & share invite link
//   AcceptInviteView        — manual code-entry fallback (critical: iOS has no deferred deep linking)
//   PairingConsentView      — explicit consent step required before pairing (Apple Guideline 1.2, P7.7)
//   BlockConfirmationView   — block-user confirmation with consequences explained (P7.7)
//   ReportView              — reason picker + code-of-conduct note for moderation reports (P7.7)
//   SafetyMenuButton        — toolbar menu exposing block/report actions on public profiles (P7.7);
//                             `canBlock: false` gives the report-only form for a surface that
//                             knows a name but no blockable identity (WP-SAFE-03)
//   ReflectionsView         — the chapter sheet's reflections part for one (bookId, chapter):
//                             a composer per example that carries an exampleId, and for each
//                             reflection only what the server confirmed (CL-114). Built by the
//                             builder in AppFeature's SocialSurfacesComposition.swift; drawn once the
//                             chapter sheet takes that builder (W2 integration). No control asks
//                             for AI feedback until the OD-09 consent exists (Q2)
//   SocialRepository        — single async data layer for all of Lane S (incl. safety methods, P7.7)
//   LiveSocialRepository    — production network implementation
//   FakeSocialRepository    — in-memory fake for tests and previews
