# Changelog

The changes in each release, newest first. There is no separate NEWS
file: this is where to look for what changed between the version you have
and a newer one. Releases from 3.0.0 to 3.1.0 are recorded in
[docs/changelogs/CHANGELOG-3.0.md](docs/changelogs/CHANGELOG-3.0.md).

<!-- Newest first, at both levels: a new release section goes above the
     ones below it, and a new entry goes directly under its own release
     heading -- not at the end of the section. The kind of change is
     carried by the `- Fix:` / `- Change:` / `- New:` that opens the
     entry; there are no per-kind subheadings.

     A section is written newest-first while the release is open, and
     sorted into New, Change, Fix when it closes -- in the same commit
     that drops `(unreleased)`. Within Change, the ones that ask the
     reader to change code come first. It is a reading order rather than
     a classification: where it is not obvious, either place will do.

     An entry says three things and stops: what changed, what to do about
     it (the migration, the replacement, the condition under which nothing
     changes), and what is excluded. It does not say how the code was
     broken, name the internals that were fixed, break down where the
     speed came from, or argue the design -- those belong in the commit
     message. Two to six lines.

     It is written for someone using the library, not someone working on
     it: with no NEWS file, this is what a reader consults before
     upgrading. An entry naming something only a C extension touches says
     so in its opening words.

     Every entry has to read on its own. Entries are looked at one at a
     time and move about within a section, so none may lean on a
     neighbour ("as well", "the producer above") or leave unnamed the
     method, class or keyword it is about. -->

## 3.1.0

CArray follows [Semantic Versioning](https://semver.org/) from this
release on. The changes from 3.0.11 to 3.1.0 are in
[docs/changelogs/CHANGELOG-3.0.md](docs/changelogs/CHANGELOG-3.0.md).
