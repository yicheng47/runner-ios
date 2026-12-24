import SwiftUI

struct FirstLaunchView: View {
    @Environment(Hosts.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @UIScaledMetric private var secondaryButtonMinHeight: CGFloat = 48

    var body: some View {
        let linkLayout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)
                    VStack(spacing: 6) {
                        VStack(spacing: 14) {
                            Image("TrailMark").resizable().frame(width: 76, height: 76)
                            Text(verbatim: "Runner")
                                .uiFont(.title, weight: .bold)
                                .foregroundStyle(Palette.text)
                                .multilineTextAlignment(.center)
                                .accessibilityIdentifier("firstLaunch.title")
                            Text("Check on your coding agents and reply from your iPhone.")
                                .uiFont(.subbody)
                                .foregroundStyle(Palette.secondary)
                                .multilineTextAlignment(.center)
                                .lineSpacing(4)
                                .frame(maxWidth: 300)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("firstLaunch.intro")
                        }
                        linkLayout {
                            Text("New to Runner?").foregroundStyle(Palette.secondary)
                            Link("Get it for your computer", destination: URL(string: "https://github.com/yicheng47/runner/releases/latest")!)
                                .fontWeight(.semibold)
                                .foregroundStyle(Palette.accent)
                                .accessibilityIdentifier("getRunner")
                        }
                        .uiFont(.sender)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity)
                    Spacer(minLength: 24)
                    VStack(spacing: 12) {
                        Text("Use your local network or Tailscale.\nNo Runner account required.")
                            .uiFont(.subbody)
                            .foregroundStyle(Palette.secondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)

                        Button {
                            store.presentPairing()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "qrcode.viewfinder")
                                    .uiScaledFont(17, weight: .semibold)
                                Text("Pair a computer")
                                    .multilineTextAlignment(.center)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .accessibilityIdentifier("pairComputer")

                        Button {
                            store.skipFirstLaunch()
                        } label: {
                            Text("Skip for now")
                                .uiFont(.body, weight: .semibold)
                                .foregroundStyle(Palette.text)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, minHeight: secondaryButtonMinHeight)
                                .background(Palette.activeTheme.isLight ? Palette.panel : Palette.raised, in: RoundedRectangle(cornerRadius: 13))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13)
                                        .strokeBorder(Palette.lineStrong, lineWidth: 1)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 13))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("skipFirstLaunch")

                        SignInDiscoveryLink {
                            store.signInToFindComputers()
                        }
                        .accessibilityIdentifier("firstLaunch.signInToFindComputers")
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                }
                .frame(minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("firstLaunch")
        }
        .background(Palette.background)
    }
}

struct SignInDiscoveryLink: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Text("Sign in to find your computers")
                    .uiFont(.subbody, weight: .semibold)
                    .foregroundStyle(Palette.accent)
                Text("Runner relay · Invite-only beta")
                    .uiFont(.meta)
                    .foregroundStyle(Palette.muted)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
struct SignInView: View {
    @Environment(Hosts.self) private var store
    private var account: AccountStore { store.account }
    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Approve this iPhone")
                            .uiFont(.title, weight: .bold)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("signIn.title")
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let remaining = max(0, Int(account.deadline?.timeIntervalSince(context.date) ?? 0))
                            let remainingText = "\(remaining / 60):\(String(format: "%02d", remaining % 60))"
                            Text("Sign in on the page that opens, then approve this iPhone. \(remainingText) left.")
                                .uiFont(.body)
                                .foregroundStyle(Palette.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("signIn.instructions")
                        }
                        if let enrollment = account.enrollment {
                            let verificationAddress = "\(enrollment.verificationUri.host ?? "")\(enrollment.verificationUri.path)"
                            VStack(spacing: 10) {
                                Text(enrollment.userCode)
                                    .uiFont(.largeTitle, weight: .bold, design: .monospaced)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.55)
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("signIn.code")
                                Text("The page shows the same code before you approve.")
                                    .uiFont(.badge)
                                    .foregroundStyle(Palette.muted)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("signIn.sameCode")
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 24)
                            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
                            Text("Or type the code at \(verificationAddress) on another device.")
                                .uiFont(.subbody)
                                .foregroundStyle(Palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("signIn.alternateDevice")
                        }
                        if account.starting { ProgressView() }
                        if let message = account.message {
                            Text(message)
                                .uiFont(.subbody)
                                .foregroundStyle(Palette.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 20)
                        Button {
                            if account.enrollment == nil { account.signIn() } else { account.openPage() }
                        } label: {
                            Text(account.enrollment == nil ? AppLocale.string("Start sign-in again") : AppLocale.string("Open sign-in page"))
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        if let url = account.enrollment?.verificationUriComplete {
                            Button {
                                UIPasteboard.general.url = url
                            } label: {
                                Text("Copy link")
                                    .uiFont(.body, weight: .bold)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, minHeight: 50)
                                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                        }
                        Text("The page opens over Runner, so the app never sees your password.")
                            .uiFont(.badge)
                            .foregroundStyle(Palette.muted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                    }
                    .foregroundStyle(Palette.text)
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .topLeading)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(Palette.background)
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarAppearanceSync()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { account.cancel() }
                        .uiFont(.body)
                        .uiTextCappedAtLarge()
                }
            }
        }
    }
}
