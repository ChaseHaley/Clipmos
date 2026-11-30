package gsi

import "core:strings"

// The short tag a kill label carries for the weapon that was active when the packet arrived, or "" when the
// weapon earns no tag. The first matching rule wins; `name` comparisons are case-sensitive, `type` ones are
// not. A Deagle headshot is "Juan Deag": includes_hs suppresses the separate "HS" extra. Event migration
// also recognises that persisted tag as a headshot.
pretty_weapon_tag :: proc(name, type: string, is_hs: bool) -> (tag: string, includes_hs: bool) {
	is_knife := strings.equal_fold(type, "Knife") || strings.contains(name, "knife")
	switch {
	case is_knife || strings.contains(name, "bayonet"):
		return "Knife", false
	case strings.contains(name, "taser"):
		return "Zeus", false
	case strings.equal_fold(type, "Grenade"):
		return "Nade", false
	case name == "weapon_awp":
		return "AWP", false
	case name == "weapon_ssg08":
		return "Scout", false
	case name == "weapon_deagle":
		return is_hs ? "Juan Deag" : "Deagle", is_hs
	case name == "weapon_revolver":
		return "R8", false
	}
	return "", false
}
