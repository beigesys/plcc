// SPDX-License-Identifier: MPL-2.0

//! `VAR_EXTERNAL`: a POU's name for a `VAR_GLOBAL`, not storage of its own.
//!
//! Left in place, a `VAR_EXTERNAL` block was laid out like a local: it got a slot in
//! the POU's state struct, and as a POU's own name it shadowed the global. So every
//! FB, function and program that declared `VAR_EXTERNAL g` read and wrote a private
//! copy (zero, never the global's initial value) and the global itself never changed.
//! Dropping the blocks before layout lets the name resolve to the global, as it does
//! for a POU that simply uses the global without declaring it.

use plcc_st::ast::{CompilationUnit, Declaration, MethodDecl, VarBlock, VarBlockKind};

fn has_external(blocks: &[VarBlock]) -> bool {
    blocks.iter().any(|b| b.kind == VarBlockKind::VarExternal)
}

fn strip(blocks: &mut Vec<VarBlock>) {
    blocks.retain(|b| b.kind != VarBlockKind::VarExternal);
}

fn methods_have_external(methods: &[MethodDecl]) -> bool {
    methods.iter().any(|m| has_external(&m.var_blocks))
}

fn declaration_has_external(d: &Declaration) -> bool {
    match d {
        Declaration::Program(p) => has_external(&p.var_blocks) || methods_have_external(&p.methods),
        Declaration::Function(f) => has_external(&f.var_blocks),
        Declaration::FunctionBlock(f) => {
            has_external(&f.var_blocks) || methods_have_external(&f.methods)
        }
        Declaration::Class(c) => has_external(&c.var_blocks) || methods_have_external(&c.methods),
        _ => false,
    }
}

/// The unit without any `VAR_EXTERNAL` block, or `None` when it has none.
pub(crate) fn strip_externals(unit: &CompilationUnit) -> Option<CompilationUnit> {
    if !unit.declarations.iter().any(declaration_has_external) {
        return None;
    }
    let mut out = unit.clone();
    for d in &mut out.declarations {
        match d {
            Declaration::Program(p) => {
                strip(&mut p.var_blocks);
                p.methods.iter_mut().for_each(|m| strip(&mut m.var_blocks));
            }
            Declaration::Function(f) => strip(&mut f.var_blocks),
            Declaration::FunctionBlock(f) => {
                strip(&mut f.var_blocks);
                f.methods.iter_mut().for_each(|m| strip(&mut m.var_blocks));
            }
            Declaration::Class(c) => {
                strip(&mut c.var_blocks);
                c.methods.iter_mut().for_each(|m| strip(&mut m.var_blocks));
            }
            _ => {}
        }
    }
    Some(out)
}
