import SwiftUI

// The remote-focus vocabulary shared views use, each the system focus engine's own modifier.

extension View {
    func remoteButtonStyle<S: ButtonStyle>(_ style: S) -> some View { buttonStyle(style) }
    func remoteButtonStyle<S: PrimitiveButtonStyle>(_ style: S) -> some View { buttonStyle(style) }

    /// A focusable view that is not a button, such as a scrollable synopsis.
    func remoteFocusable() -> some View { focusable() }

    /// A text field the remote can move to. tvOS focuses text fields on its own.
    func remoteTextField() -> some View { self }

    /// Back while focus is inside this view.
    func remoteExitCommand(_ action: @escaping () -> Void) -> some View { onExitCommand(perform: action) }

    /// Holding Select on this control.
    func remoteLongPress(perform action: @escaping () -> Void) -> some View {
        // Ahead of the control's own press handling: a held Select runs this and never also the press.
        highPriorityGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in action() })
    }

    /// What holding Select on this control offers.
    func remoteContextMenu(_ actions: [MenuAction]) -> some View {
        contextMenu {
            ForEach(actions) { MenuActionButton(action: $0) }
        }
    }

    /// A yes-or-cancel question, such as signing out.
    func remoteConfirm(_ title: String, isPresented: Binding<Bool>, message: String, action: MenuAction) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: .visible) {
            Button(action.title, role: action.isDestructive ? .destructive : nil, action: action.action)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(message)
        }
    }

    func remoteSheet<Content: View>(
        isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content().onExitCommand { isPresented.wrappedValue = false }
        }
        .closesModalOnBack(isPresented.wrappedValue) { isPresented.wrappedValue = false }
    }

    /// Back while a modal is up closes the modal, wherever the press lands. Left to the system, a Back
    /// that reached the page under the modal moved focus to the tab bar or out of the app.
    private func closesModalOnBack(_ isPresented: Bool, close: @escaping () -> Void) -> some View {
        onExitCommand(perform: isPresented ? close : nil)
    }

    func remoteFocusSection() -> some View { focusSection() }

    /// `focused(_:equals:)`; the Mac also updates the binding from its focus engine.
    func remoteFocused<Value: Hashable>(_ binding: FocusState<Value?>.Binding, equals value: Value) -> some View {
        focused(binding, equals: value)
    }

    func remoteFocused(_ binding: FocusState<Bool>.Binding) -> some View { focused(binding) }

    /// The control a newly shown page starts on. tvOS gets this from the page's `defaultFocus`.
    func remoteDefaultFocus() -> some View { self }

    /// A text field for a web address: the URL keyboard, no autocorrection or capitals.
    func urlEntry() -> some View {
        textContentType(.URL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
    }

    /// Full-screen pages such as the Remote Input Tester.
    func hidesTabBar() -> some View { toolbar(.hidden, for: .tabBar) }

    /// Back pops this navigation stack's top page. tvOS's NavigationStack does that itself.
    func remotePopHandler(isEnabled: Bool, pop: @escaping () -> Void) -> some View { self }

    func remotePlayPause(_ action: @escaping () -> Void) -> some View { onPlayPauseCommand(perform: action) }

    /// Up, Down, Left or Right on this control. The Mac keeps focus in place when the action returns
    /// true; tvOS's focus engine decides that itself.
    func remoteMoveCommand(_ action: @escaping (MoveCommandDirection) -> Bool) -> some View {
        onMoveCommand { _ = action($0) }
    }

    func remoteCover<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        fullScreenCover(isPresented: isPresented, content: content)
    }

    func remoteCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        fullScreenCover(item: item, onDismiss: onDismiss) { shown in
            content(shown).onExitCommand { item.wrappedValue = nil }
        }
        .closesModalOnBack(item.wrappedValue != nil) { item.wrappedValue = nil }
    }

    func remoteSearchable(text: Binding<String>, prompt: Text) -> some View {
        searchable(text: text, prompt: prompt)
    }
}

/// A row of choices the remote moves along, such as the Library's lists or a show's episode ranges.
struct TabsPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { option in
                Text(label(option)).tag(option)
            }
        }
        .pickerStyle(.tabs)
    }
}

/// One value out of a few, behind a single button: the Library's sort order.
struct ChoiceMenu<Value: Hashable>: View {
    let title: String
    let systemImage: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { option in
                    Text(label(option)).tag(option)
                }
            }
        } label: {
            Image(systemName: systemImage)
        }
    }
}

/// A button that opens a menu of choices, such as a show's list status.
struct ActionMenu<Label: View>: View {
    let actions: [MenuAction]
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu {
            ForEach(actions) { MenuActionButton(action: $0) }
        } label: {
            label()
        }
    }
}

private struct MenuActionButton: View {
    let action: MenuAction

    var body: some View {
        Button(role: action.isDestructive ? .destructive : nil, action: action.action) {
            if action.isChecked {
                Label(action.title, systemImage: "checkmark")
            } else if let image = action.systemImage {
                Label(action.title, systemImage: image)
            } else {
                Text(action.title)
            }
        }
    }
}
