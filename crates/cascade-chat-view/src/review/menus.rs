//! The menus of the Changes tab: what GitHub's have, in its words.
use super::*;

impl Review {
    pub(super) fn commits_menu(&self) -> Card {
        let h = &self.hub;
        let Some(data) = &self.data else { return div() };
        let commits = &data.pull.commits;
        let last = commits.len().saturating_sub(1);
        let note =
            |title: &'static str, under: String| div().child(title).child(div().text_size(12.).text_color(h.muted).child(under));
        let some = |n: usize| if n == 1 { "1 commit".to_string() } else { format!("{n} commits") };
        // The first commit after the one last reviewed.
        let reviewed = data
            .pull
            .viewer_latest_review
            .as_ref()
            .and_then(|r| r.commit.as_ref())
            .and_then(|c| commits.iter().position(|x| x.oid == c.oid));
        let (since, under) = match reviewed {
            None => (None, "No previous review found".into()),
            Some(at) if at == last => (None, "No new commits since last review".into()),
            Some(at) => (Some((at + 1, last)), some(last - at)),
        };
        let now = chrono_now();
        let rows = commits.iter().enumerate().map(|(ix, c)| {
            let on_it = self.picking.is_some_and(|(from, to)| (from..=to).contains(&ix));
            item(
                h,
                ("commit", ix),
                Some(tick(h, on_it)),
                div().min_w_0().child(div().truncate().child(c.message_headline.clone())).child(
                    div()
                        .horizontal()
                        .gap(8.)
                        .text_size(12.)
                        .text_color(h.muted)
                        .child(div().flex_1().min_w_0().truncate().child(format!(
                            "{} committed {}",
                            c.who(),
                            ago(&c.committed_date, now)
                        )))
                        .child(div().font_family(MONO).child(c.abbreviated_oid.clone())),
                ),
                false,
            )
            .on_click(action(move |p| {
                p.picking = picked(p.picking, ix);
            }))
        });
        let body = div()
            .py(8.)
            .child(
                item(h, "all", Some(tick(h, self.picking.is_none())), note("All commits", some(commits.len())), false)
                    .on_click(action(|p| p.show_commits(None))),
            )
            .child(
                item(
                    h,
                    "since",
                    Some(tick(h, since.is_some() && self.picking == since)),
                    note("Changes since your last review", under),
                    since.is_none(),
                )
                .when_some(since, |d, since| d.on_click(action(move |p| p.show_commits(Some(since))))),
            )
            .child(rule(h))
            .child(heading(h, "Select a range of commits"))
            .children(rows);
        popup(h, Anchor::TopLeft, 320., body, Review::shut_menu)
    }
    pub(super) fn gear_menu(&self) -> Card {
        let (h, p, inner) = (&self.hub, &self.prefs, self.menu == Some(Menu::Space));
        // Another item under the pointer shuts the inner list.
        let turn = |to: Menu| move |p: &mut Review| p.menu = Some(to.clone());
        let back = || turn(Menu::Gear);
        let set = |f: fn(&mut Prefs)| {
            action(move |page: &mut Self| {
                page.menu = None;
                page.prefer(f)
            })
        };
        let key = div()
            .px(5.)
            .h(18.)
            .horizontal()
            .items_center()
            .rounded(6.)
            .border_1()
            .border_color(h.line)
            .bg(h.ground)
            .font_family(MONO)
            .text_size(11.)
            .text_color(h.muted)
            .child("i");
        // A press on the menu is not one outside its inner list.
        let body = div()
            .py(8.)
            .child(heading(h, "Layout"))
            .child(item(h, "unified", Some(tick(h, !p.split)), "Unified", false).on_hover(back()).on_click(set(|p| p.split = false)))
            .child(item(h, "split", Some(tick(h, p.split)), "Split", false).on_hover(back()).on_click(set(|p| p.split = true)))
            .child(rule(h))
            .child(
                div()
                    .child(
                        item(
                            h,
                            "space",
                            Some(tick(h, false)),
                            div()
                                .horizontal()
                                .items_center()
                                .justify_between()
                                .child(div().child("Whitespace changes").child(
                                    div().text_size(12.).text_color(h.muted).child(if p.space {
                                        "Always hide"
                                    } else {
                                        "Always show"
                                    }),
                                ))
                                .child(oct("chevron-right", 16., h.muted)),
                            false,
                        )
                        .on_hover(turn(Menu::Space))
                        .on_click(action(|page| {
                            page.menu = Some(Menu::Space);
                        })),
                    )
                    .when(inner, |d| {
                        d.child(
                            div().absolute().left_0().top_0().size_0().child(popup(
                                h,
                                Anchor::TopRight,
                                180.,
                                div()
                                    .py(8.)
                                    .child(
                                        item(h, "show", Some(tick(h, !p.space)), "Always show", false)
                                            .on_click(set(|p| p.space = false)),
                                    )
                                    .child(
                                        item(h, "hide", Some(tick(h, p.space)), "Always hide", false)
                                            .on_click(set(|p| p.space = true)),
                                    ),
                                Review::shut_menu,
                            )),
                        )
                    }),
            )
            .child(rule(h))
            .child(
                item(
                    h,
                    "minimize",
                    Some(tick(h, p.minimized)),
                    div().horizontal().items_center().justify_between().child("Minimize comments").child(key),
                    false,
                )
                .on_hover(back())
                .on_click(set(|p| p.minimized = !p.minimized)),
            )
            .child(rule(h))
            .child(
                item(h, "compact", Some(tick(h, p.compact)), "Compact line height", false)
                    .on_hover(back())
                    .on_click(set(|p| p.compact = !p.compact)),
            );
        // With the inner list open, a press in it is not one outside.
        let shut = Review::shut_menu;
        popup(h, Anchor::TopRight, 260., body, shut)
    }
    pub(super) fn filter_menu(&self) -> Card {
        let (h, f) = (&self.hub, &self.filter);
        let mut kinds: std::collections::BTreeMap<String, usize> = Default::default();
        for file in &self.files {
            *kinds.entry(extension(&file.path)).or_default() += 1
        }
        let set = |change: Rc<dyn Fn(&mut Filter)>| {
            action(move |p: &mut Self| {
                change(&mut p.filter);
                p.lay(true)
            })
        };
        let kinds = kinds.into_iter().enumerate().map(|(ix, (kind, n))| {
            let held = f.extensions.contains(&kind);
            item(
                h,
                ("kind", ix),
                Some(checkbox(h, held)),
                div().horizontal().justify_between().child(kind.clone()).child(count(h, n)),
                false,
            )
            .on_click(set(Rc::new(move |f| {
                if !f.extensions.remove(&kind) {
                    f.extensions.insert(kind.clone());
                }
            })))
        });
        let more = |id: &'static str, label: &'static str, held: bool, change: fn(&mut Filter)| {
            item(h, id, Some(checkbox(h, held)), label, false).on_click(set(Rc::new(change)))
        };
        let body = div()
            .py(8.)
            .child(heading(h, "File extensions"))
            .children(kinds)
            .child(rule(h))
            .child(heading(h, "More"))
            .child(more("manifests", "Only manifest files", f.manifests, |f| f.manifests = !f.manifests))
            .child(more("deleted", "Deleted files", !f.no_deleted, |f| f.no_deleted = !f.no_deleted))
            .child(more("vendored", "Vendored files", !f.no_vendored, |f| f.no_vendored = !f.no_vendored))
            .child(more("viewed", "Viewed files", !f.no_viewed, |f| f.no_viewed = !f.no_viewed))
            .when(f.set(), |d| {
                d.child(rule(h)).child(
                    item(h, "clear", Some(oct("x", 16., h.muted)), "Clear all filters", false)
                        .on_click(set(Rc::new(|f| *f = Filter { text: std::mem::take(&mut f.text), ..Default::default() }))),
                )
            });
        popup(h, Anchor::TopLeft, 260., body, Review::shut_menu)
    }
    pub(super) fn file_menu(&self, file: &File) -> Card {
        let h = &self.hub;
        let goes = |id: &'static str, icon: &'static str, label: &'static str, way: &'static str| {
            let path = file.path.clone();
            item(h, id, Some(oct(icon, 16., h.muted)), label, false).on_click(action(move |p| p.open(p.file_url(way, &path))))
        };
        let folded = |id: &'static str, label: &'static str, shut: bool| {
            item(h, id, Some(oct(if shut { "fold" } else { "unfold" }, 16., h.muted)), label, false).on_click(action(move |p| {
                p.menu = None;
                p.folded = if shut { p.files.iter().map(|f| f.path.clone()).collect() } else { HashSet::new() };
                p.lay(false)
            }))
        };
        let there = file.status != Status::Deleted;
        let branch = there && self.opened() && self.range.is_none();
        let local = self.local();
        let path = file.path.clone();
        let body = div()
            .py(8.)
            .when(there && local, |d| {
                d.child(item(h, "view", Some(oct("eye", 16., h.muted)), "Open file", false).on_click(action(move |p| {
                    p.menu = None;
                    (p.tell)(json!({ "type": "openFile", "path": path }))
                })))
            })
            .when(there && !local, |d| d.child(goes("view", "eye", "View file", "blob")))
            .when(branch, |d| {
                d.child(goes("edit", "pencil", "Edit file", "edit")).child(goes("delete", "trash", "Delete file", "delete"))
            })
            .when(there, |d| d.child(rule(h)))
            .child(folded("shut-all", "Collapse all files", true))
            .child(folded("open-all", "Expand all files", false));
        popup(h, Anchor::TopRight, 220., body, Review::shut_menu)
    }
    pub(super) fn line_menu(&self, at: &DiffLinePosition, place: Point) -> Card {
        let h = &self.hub;
        let number = |side: DiffSide| if side == DiffSide::Original { 'L' } else { 'R' };
        // The lines picked, when it is one of them that was pressed.
        let range = self
            .selected
            .clone()
            .filter(|r| {
                r.path() == at.path()
                    && r.side() == r.end_side()
                    && r.side() == at.side()
                    && (r.start()..=r.end()).contains(&at.line())
            })
            .unwrap_or_else(|| DiffLineRange::new(at.path().clone(), at.side(), at.line(), at.line()));
        let name = if range.start() == range.end() {
            format!("line {}{}", number(at.side()), at.line())
        } else {
            format!("lines {0}{1} to {0}{2}", number(at.side()), range.start(), range.end())
        };
        let lead = |icon: &'static str| Some(oct(icon, 16., h.muted));
        let text = self.selected_text.clone();
        let lines = self.text_of(&range).join("\n");
        let copied = if text.is_empty() { lines } else { text };
        let url = self.line_url(at);
        let path = at.path().to_string();
        let whole = self.at.get(&path).map(|ix| &self.files[*ix]).filter(|f| f.hides() && self.expands());
        let has = self.threads.iter().any(|t| self.position(t).as_ref() == Some(at));
        let (plain, suggest, fold, near) = (range.clone(), range.clone(), at.clone(), path.clone());
        let local = self.local();
        let discard = self.discard_at(at);
        let body = div()
            .py(8.)
            .when(!local, |d| d.child(
                item(h, "comment", lead("comment"), format!("Add comment on {name}"), false)
                    .on_click(action(move |p| p.comment_on(plain.clone(), Some(false)))),
            ))
            .when(at.side() == DiffSide::Modified && !local, |d| {
                d.child(
                    item(h, "suggest", lead("file-diff"), "Add comment with suggested change", false)
                        .on_click(action(move |p| p.comment_on(suggest.clone(), Some(true)))),
                )
            })
            .when(has, |d| {
                d.child(
                    item(h, "threads", lead("comment-discussion"), "Collapse or expand comments", false)
                        .on_click(action(move |p| p.flip_at(&fold))),
                )
            })
            .when(!local, |d| d.child(rule(h)))
            .child(item(h, "copy", lead("copy"), "Copy", false).on_click(action(move |p| p.copy("line", copied.clone()))))
            .when(!local, |d| d.child(item(h, "link", lead("link"), "Copy link", false).on_click(action(move |p| p.copy("line", url.clone())))))
            .when(whole.is_some(), |d| {
                d.child(rule(h)).child(item(h, "expand", lead("unfold"), "Expand all lines", false).on_click(action(move |p| {
                    p.menu = None;
                    p.with_contents(near.clone(), |f| f.all = true)
                })))
            })
            // The app asks before anything is put back (`DiscardChangeController`).
            .children(discard.map(|selection| {
                div().child(rule(h)).child(item(h, "discard", lead("trash"), "Discard change…", false).on_click(action(move |p| {
                    p.menu = None;
                    (p.tell)(json!({ "type": "discard", "selection": selection }))
                })))
            }));
        let shut = Review::shut_menu;
        let panel = popup(h, Anchor::TopLeft, 300., body, shut);
        div().absolute().left(place.x).top(place.y).size_0().child(panel)
    }
    pub(super) fn submit_menu(&self) -> Card {
        let h = &self.hub;
        let Some(data) = &self.data else { return div() };
        let own = data.viewer.login == self.author();
        let words = self.editors.iter().find(|e| e.place == Place::Review);
        let said = words.is_some_and(|e| !e.text.edit.text.trim().is_empty());
        let choice = |event: &'static str, title: &'static str, under: &'static str, off: bool| {
            let held = self.verdict == event;
            div()
                .called(event)
                .horizontal()
                .gap(8.)
                .py(4.)
                .child(
                    div()
                        .mt(3.)
                        .size(14.)
                        .rounded_full()
                        .border_1()
                        .border_color(if held { h.accent_strong } else { h.muted })
                        .when(held, |d| d.border(4.)),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .child(div().font_weight(500.).child(title))
                        .child(div().text_size(12.).text_color(h.muted).child(under)),
                )
                .map(|d| {
                    if off {
                        d.opacity(0.5).cursor_not_allowed()
                    } else {
                        d.cursor_pointer().on_click(action(move |p| {
                            p.verdict = event;
                        }))
                    }
                })
        };
        let comments = self.pending.as_ref().map_or(0, |p| p.count);
        let sending = self.busy.contains("submit") || words.is_some_and(|e| e.uploading > 0);
        let empty = !said && (self.verdict == "REQUEST_CHANGES" || (self.verdict == "COMMENT" && comments == 0));
        let body = div()
            .p(16.)
            .gap(12.)
            .child(
                div()
                    .horizontal()
                    .items_center()
                    .justify_between()
                    .child(div().font_weight(600.).child("Finish your review"))
                    .child(icon_button(h, "close", "x", 28.).on_click(action(|p| p.shut_menu()))),
            )
            .children(words.map(|e| self.editor(e)))
            .child(
                div()
                    .gap(4.)
                    .child(choice("COMMENT", "Comment", "Submit general feedback without explicit approval.", false))
                    .child(choice(
                        "APPROVE",
                        "Approve",
                        if own {
                            "Pull request authors can't approve their own pull requests."
                        } else {
                            "Submit feedback and approve merging these changes."
                        },
                        own,
                    ))
                    .child(choice(
                        "REQUEST_CHANGES",
                        "Request changes",
                        if own {
                            "Pull request authors can't request changes on their own pull requests."
                        } else {
                            "Submit feedback suggesting changes."
                        },
                        own,
                    )),
            )
            .when(comments > 0, |d| {
                d.child(div().text_size(12.).text_color(h.muted).child(if comments == 1 {
                    "1 pending comment goes with it.".into()
                } else {
                    format!("{comments} pending comments go with it.")
                }))
            })
            .children(self.error.clone().map(|said| div().text_size(12.).text_color(h.bad).child(said)))
            .child(
                div()
                    .horizontal()
                    .items_center()
                    .gap(8.)
                    .when(comments > 0, |d| {
                        d.child(
                            button(
                                h,
                                "discard",
                                if self.copied.as_deref() == Some("discard") { "Discard the comments?" } else { "Discard review" },
                                Kind::Danger,
                                false,
                                sending,
                            )
                            .on_click(action(|p| p.discard_review())),
                        )
                    })
                    .child(div().flex_1())
                    .child(
                        button(h, "send", "Submit review", Kind::Primary, false, empty || sending)
                            .when(!empty && !sending, |d| d.on_click(action(|p| p.submit()))),
                    ),
            );
        popup(h, Anchor::TopRight, 480., body.called("review-drop"), Review::shut_menu)
    }
    pub(super) fn submit(&mut self) {
        let Some(data) = &self.data else { return };
        if self.busy.contains("submit") || self.editors.iter().any(|e| e.place == Place::Review && e.uploading > 0) {
            return;
        }
        let body = self.editors.iter().find(|e| e.place == Place::Review).map(|e| e.text.edit.text.to_string()).unwrap_or_default();
        if body.trim().is_empty() && (self.verdict == "REQUEST_CHANGES" || (self.verdict == "COMMENT" && self.pending.is_none())) {
            return;
        }
        let params = json!({ "op": "submit", "pull": data.pull.id, "review": self.pending.as_ref().map(|p| &p.id), "head": data.pull.head_ref_oid, "event": self.verdict, "body": body });
        self.write("submit".into(), params, |p, good| {
            if good {
                p.editors.retain(|e| e.place != Place::Review);
                (p.menu, p.verdict) = (None, "COMMENT");
            }
        });
    }
    fn discard_review(&mut self) {
        let Some(review) = self.pending.as_ref().map(|p| p.id.clone()) else { return };
        // Its comments are gone for good: asked twice, as a comment's Delete is.
        if !self.sure("discard") {
            return;
        }
        self.write("submit".into(), json!({ "op": "discard", "review": review }), |p, good| {
            if good {
                p.menu = None;
            }
        });
    }

    // MARK: Suggestions

    pub(super) fn open_apply(&mut self, comment: Option<String>) {
        let fixes = self.fixes_of(comment.as_deref());
        let name = match fixes.as_slice() {
            [one] => format!("Update {}", one.path.rsplit('/').next().unwrap_or(&one.path)),
            _ => "Apply suggestions from code review".into(),
        };
        self.headline.set(name);
        // Who suggested them is named, as on GitHub.
        let me = self.data.as_ref().map_or("", |d| &d.viewer.login).to_string();
        let mut by: Vec<String> = fixes.iter().filter(|f| f.by != me && !f.by.is_empty()).map(|f| f.by.clone()).collect();
        by.sort();
        by.dedup();
        self.message.set(by.join("\n"));
        self.open_menu(Menu::Apply(comment));
    }
    fn fixes_of(&self, comment: Option<&str>) -> Vec<Fix> {
        match comment {
            None => self.batch.clone(),
            Some(key) => {
                self.threads.iter().flat_map(|t| self.fixes(t)).filter(|f| format!("{}/{}", f.comment, f.nth) == key).collect()
            }
        }
    }
    pub(super) fn apply_menu(&self) -> Card {
        let h = &self.hub;
        let sending = self.busy.contains("apply");
        let frame = || div().rounded(6.).border_1().border_color(h.line).bg(h.page);
        let batch = self.menu == Some(Menu::Apply(None));
        let body = div()
            .p(16.)
            .gap(8.)
            .child(div().font_weight(600.).child("Commit message"))
            .child(frame().h(32.).horizontal().items_center().child(field(&self.headline, h.fg).text_size(14.)))
            .child(frame().p(4.).child(field(&self.message, h.fg).text_size(14.)))
            .children(self.error.clone().map(|said| div().text_size(12.).text_color(h.bad).child(said)))
            .child(
                div()
                    .horizontal()
                    .gap(8.)
                    .when(batch, |d| {
                        d.child(button(h, "drop", "Discard batch", Kind::Danger, false, sending).on_click(action(|p| {
                            p.batch.clear();
                            p.menu = None;
                        })))
                    })
                    .child(div().flex_1())
                    .child(
                        button(
                            h,
                            "commit",
                            if batch { "Commit suggestions" } else { "Commit changes" },
                            Kind::Primary,
                            false,
                            sending,
                        )
                        .when(!sending, |d| d.on_click(action(|p| p.apply()))),
                    ),
            );
        popup(h, Anchor::TopRight, 360., body, Review::shut_menu)
    }
    fn apply(&mut self) {
        let (Some(Menu::Apply(comment)), Some(data)) = (self.menu.clone(), &self.data) else { return };
        let fixes = self.fixes_of(comment.as_deref());
        let (headline, message) = (self.headline.edit.text.to_string(), self.message.edit.text.to_string());
        if headline.trim().is_empty() || fixes.is_empty() {
            return;
        }
        let pull = &data.pull;
        let params = json!({ "op": "apply", "pull": pull.id, "head": pull.head_ref_oid, "repository": pull.head_repository.as_ref().map(|r| &r.name_with_owner), "branch": pull.head_ref_name,
            "headline": headline, "message": message, "suggestions": fixes });
        let threads: Vec<String> = self
            .threads
            .iter()
            .filter(|t| t.viewer_can_resolve && t.comments.iter().any(|c| fixes.iter().any(|f| f.comment == c.id)))
            .map(|t| t.id.clone())
            .collect();
        self.write("apply".into(), params, move |p, good| {
            if good {
                p.menu = None;
                p.batch.clear();
                // What was suggested is done, as GitHub has it.
                for thread in threads {
                    p.write(format!("resolve/{thread}"), json!({ "op": "resolve", "thread": thread, "on": true }), |_, _| {})
                }
                p.load()
            }
        });
    }
}
