

# clang >= 22 (the bindings these scripts expect are older):
# - the declaration of a canonical type is its first one, for mupdf's structs
#   the memberless `typedef struct fz_x fz_x;`, not the definition
# - unnamed structs, unions and enums have a spelling, `(unnamed union at
#   ...)`, which was empty
def _definition_first(get_declaration):
    def wrapper(type_):
        cursor = get_declaration(type_)
        if cursor.kind in (
                clang.cindex.CursorKind.STRUCT_DECL,
                clang.cindex.CursorKind.UNION_DECL,
                clang.cindex.CursorKind.ENUM_DECL,
                ):
            return cursor.get_definition() or cursor
        return cursor
    return wrapper


def _unnamed_is_empty(spelling):
    def wrapper(cursor):
        ret = spelling.fget(cursor)
        if cursor.kind.is_declaration() and ('(unnamed' in ret or '(anonymous' in ret):
            return ''
        return ret
    return property(wrapper)


if clang:
    clang.cindex.Type.get_declaration = _definition_first(clang.cindex.Type.get_declaration)
    clang.cindex.Cursor.spelling = _unnamed_is_empty(clang.cindex.Cursor.spelling)
