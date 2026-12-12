# SON DURUM — Ticket Board (12 Aralık 2026)

Daemon'a yüklendi: `tern plugin reload ticket-board` → exit 0 (yükleme hatasında exit 1). `tern plugin list --json`: **ticket-board 0.5.0**, durum **ready**, tek kayıt, sorun yok. Reload öncesi/sonrası `tickets.jsonl` sha256 aynı; açık board pane yoktu, düzenleme kaybı olmadı.

## Kaynak ve veri
- `~/.config/tern/plugins/ticket-board.path` → `~/dev/tern-ticket` (doğru).
- Tek store: `~/.local/state/tern/plugin-data/ticket-board/tickets.jsonl`; yanında `projects.jsonl`; görseller `visuals/<sha256>.png`. İkinci store açma.

## Açma ve reload
- **Ctrl+Alt+O** (tr'de fiziksel `key_o`) veya palet › **Open Ticket Board**: kendi sekmesinde açar, mevcut tahtayı çoğaltmaz.
- Widget barındaki **Tickets**: tahtayı o anki sekmenin sağında dikey split açar.
- Reload sonrası eski açık board blokları eski yüzeyi gösterebilir; kullanıcı Ctrl+Alt+O ile yeniden açmalı.

## Metin ticket akışı
`n` yeni fikir (inbox) · `e` düzenle · `d` taslak · `a` onay · `c` yalnızca **proje** tahminini onaylar · `Enter` implementasyon ajanı · `s` durum · `b` blok · `Ctrl+D` insan `done` · `r` reload. Eski metin ticket verb'leri ve alanları değişmedi.

## Görsel ticket akışı
1. `n` ile ham fikri yaz; `v` ile **Inbox**'ta seç.
2. Detayda **Visual draft** → `visual: true` + normal drafting ajanı.
3. Ajan salt-okunur inceler; **before** PNG, **proposal** mockup PNG ve **preserve** metniyle `handback.py draft --before ... --proposal ... --preserve ...` verir. Board Before/Proposal gösterir.
4. **Revise** (not varsa **Edit revision**) → `revision_note`; `d` yeni taslak ister; yeni proposal gelene kadar `a` reddeder.
5. `a` → `open`; `visual`, before/proposal digest'leri ve preserve korunur. Proje tahmini yalnız `c` ile onaylandıysa uygulanır.
6. `Enter` implementasyon ajanı (görsel ticket `a` olmadan atlanamaz). Ajan `handback.py status <id> review --done ... --check ... --after ...` verir; Board store'u kendi izler, `r` gerekmez. Review'da Before/Proposal/After birlikte görünür; `done` insanındır.

## Doğrulanan testler
| Komut | Sonuç |
| --- | --- |
| `luau tests/run.luau` | PASS 271 |
| `python3 tests/handback_test.py` | PASS 152 |
| window testi (awk splice + `luau`) | PASS 53 |
| `luau-compile --null` (host, window, board, model, tests) | exit 0 |

VisualSmoke gizli GUI testi geçti. **Enter ile gerçek ajan açma test edilmedi**; dispatch yalnız stub testlerinde.

## Sınırlar ve sıradaki adım
- Milestone gruplama hazır değil; **proje filtreleme var** (`p` / Projects görünümü).
- Otomatik ekran görüntüsü yok; PNG'leri ajan üretip mutlak yol vermeli. PNG kontrolü yapısal (imza/CRC/IEND), decode değil.
- Eski açık board blokları yeniden açılmalı; gerçek `Enter` dispatch'i canlıda denenmeli.
- Sıradaki adım: **Ctrl+Alt+O**, `n` ile ilk gerçek ticket. Yalıtılmış GUI testi için `oma-use bg` gizli oturumu + özel HOME/XDG, `TERN_CONFIG_DIR` ve ayrı daemon kullanılır.
