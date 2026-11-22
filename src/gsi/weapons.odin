package gsi

import "core:strings"

// The short tag a kill label carries for the weapon that was active when the packet arrived, or "" when the
// weapon earns no tag. The first matching rule wins; `name` comparisons are case-sensitive, `type` ones are
// not. A Deagle headshot is "Juan Deag", which also suppresses the separate "HS" extra.
pretty_weapon_tag :: proc(name, type: string, is_hs: bool) -> string {
	is_knife := strings.equal_fold(type, "Knife") || strings.contains(name, "knife")
	switch {
	case is_knife || strings.contains(name, "bayonet"):
		return "Knife"
	case strings.contains(name, "taser"):
		return "Zeus"
	case strings.equal_fold(type, "Grenade"):
		return "Nade"
	case name == "weapon_awp":
		return "AWP"
	case name == "weapon_ssg08":
		return "Scout"
	case name == "weapon_deagle":
		return is_hs ? "Juan Deag" : "Deagle"
	case name == "weapon_revolver":
		return "R8"
	}
	return ""
}
