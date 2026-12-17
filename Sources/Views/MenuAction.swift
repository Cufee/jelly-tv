/// One choice in a menu: a list-status menu, or what holding Select on an episode offers. Menus are
/// data so each platform can draw them the way its remote drives them (`ActionMenu`, `remoteContextMenu`).
struct MenuAction: Identifiable {
    let title: String
    var systemImage: String? = nil
    var isChecked = false
    var isDestructive = false
    let action: () -> Void

    var id: String { title }
}
