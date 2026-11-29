/// Avatar letter for a member's circle avatar (v0.6.34 QA).
///
/// A member name can be empty — an older app version, a blank
/// display name at sign-up, or a hand-written RTDB node — and
/// `name[0]` on an empty string throws a RangeError that crashes
/// the whole screen build (home member list, map markers, alerts
/// centre, chat message info, call screens). Every `name[0]` site
/// must use this: '?' for an empty name, the first character
/// otherwise. Pure, unit-tested.
String avatarLetter(String name) => name.isEmpty ? '?' : name[0];
