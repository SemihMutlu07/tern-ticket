# Bulgular — ticket-board tasarım bilgisi

Bu dosya, Linear/tsk araştırması ve 30 subagent'lık incelemeden **geçerli ve istendiği
doğrulanan** bulguları toplar. Compact sonrası devam için tek referans budur.
Durum: 0.4.0, `luau tests/run.luau` 128 PASS, `python3 tests/handback_test.py` 37 PASS.

## 1. Kaynaklar ve erişim

| Kaynak | Yer | Nasıl sorgulanır |
|---|---|---|
| Kasa vault | `~/dev/kasa-vault` (`~/Kasa` YOK) | `KASA_ROOT=~/dev/kasa-vault python3 -B $KASA_ROOT/_vault/scripts/kasa-context.py --query "<terim>"`; hub'lar: `PROJELER.md`, `TODO.md`, `AGENTS.md`, `handoff/` |
| Obsidian | kayıtlı: `~/dev/semih_apple` (boş); gerçek içerik: `kasa-vault` içindeki `.obsidian` | `grep -rn --include='*.md' --exclude-dir=.obsidian -i 'X' ~/dev/kasa-vault`; notları wikilink değil **vault-relative path** ile alıntıla |
| brik | `~/dev/brik` (ücretli), biletler Abacus'ta `BRI-*` | proje satırı: `{slug:"brik", name:"Brik", cwd:"~/dev/brik", aliases:["brik","BRI"]}` |
| Pi | `pi` 1.9.0, `~/.pi/agent/…`, oturumlar `~/.pi/agent/sessions/<cwd>/*.jsonl` | sadece kanıt olarak oturum yolu alıntıla; bağlama girme |
| voxtype | `/usr/bin/voxtype` 1.3.2, systemd aktif, F3 basılı-tut → `~/.local/bin/voxtype-dictate` | config: `engine=whisper, model=small, mode=remote` → Groq `whisper-large-v3`; API anahtarı **düz metin** (risk) |
| Omarchy | `~/.config/hypr` canlı; `~/dev/omarchy` upstream; `~/dev/omarchy-config` ayna | tuş sahibi: `hyprctl binds \| grep -i -B3 -A6 'key: X'`; düzen: `hyprctl getoption input:kb_options` |
| Transcript | omp: `~/.omp/agent/sessions/<cwd>/*.jsonl` (JSONL); opencode: `~/.local/share/opencode/opencode.db` (SQLite); Tern: `daemon.state` (binary) | `sed -n 'A,Bp' <file>.jsonl`; DB'yi satır alıntılayamazsın → `session_id+seq` |
| www.kasa.com.tr | çelik kasa satan bir e-ticaret sitesi | **tern-ticket ile ilgisi yok**; entegre edilmemeli |

## 2. Draft pipeline kuralları

- `n` → ham düşünce (`inbox`, `raw` verbatim). `d` → agent yalnızca `draft_*` yazar
  (`handback.py draft`), durum `draft`. `a` → onay (`draft → open`). `⇧R` → araştırma
  (yalnız `open`). `Enter` → dispatch (yalnız onaylı; `inbox/draft` reddedilir).
- **Proje opsiyonel**: kanıt yoksa boş bırak. Yeni proje yalnızca öneri olarak
  (`draft_project_proposal` + soru), asla otomatik kayıt.
- **Alias eşleştirme** (deterministik): normalize (küçük harf, noktalama → boşluk);
  tam alias = 100, isim/slug = 80, anahtar kelime = 10×eşleşme. Tek en iyi ve ≥80 →
  yüksek; >0 → orta (⚠, `c` ile onay); yoksa proje yok.
- **Kanıt dilbilgisi**: `[code:path:L88] [vault:rel/path:L12] [web:URL] [ticket:T-042] [tr:path@14:20]`;
  kaynak yoksa `unverified: <iddia>` yaz, kaynak uydurma.
- **Onay sınırı** (en az yetki): draft aşaması yalnız bilet/store/registry + kayıtlı repo okur;
  vault/transcript/web yalnız onay sonrası araştırmada; secret/env/clipboard/başkalarının
  dosyaları hiçbir zaman.

## 3. Draft UI planı (uygulanan + plan)

- Detay kartında tam draft önizlemesi: başlık diff'i (`del` → `ins`), scope, kabul
  kriterleri, açık sorular. (uygulandı)
- `Space` → tam genişlik overlay inceleme sayfası (Raw / Title diff / Scope /
  Acceptance / Project guess / Questions / Apply on `a`). (uygulandı)
- `e` draft'ta `draft_title` düzenler (kanonik başlığı değil). (uygulandı)
- Onay özeti: ne uygulandı, ne saklandı (`project withheld (confirm: c)`).
- Async feed: `drafting…` → pane açıldı → `Draft · pending` → `landed` → `failed`.
  Satır rozeti: Links hücresine `· draft pending`.
- 320px kartta `ins/del` span'lı text; tam overlay'de `ui.diff` split.

## 4. Yaşam döngüsü düzeltmeleri (uygulandı)

1. Onay, `draft_base` yoksa veya eşleşmiyorsa reddedilir.
2. `b` draft'tan engellenir (`draft → blocked → s → open` onayı atlatamaz).
3. Çift tık `activate` artık `perform("dispatch")` üzerinden gider (kapıyı atlamaz).
4. `e` draft'ta `draft_title` düzenler; kanonik başlık ezilmez.
5. Yeniden draft, eski `draft_*` ve `draft_confirmed` alanlarını temizler.

## 5. İsimlendirme ve ipuçları

- `inbox` = senin yazdığın ham; `draft` = agent önerisi, onay bekler; `open` = onaylı.
  `triage` bir eylem/çıkış, yeniden adlandırma değil.
- Dock ipucu bağlama göre: normal / draft (a approve · c confirm · d re-draft ·
  e edit draft · space review) / yazma (`↵ save · esc cancel`); genişliğe göre kısalır.

## 6. Dış desenler

- Plane Intake: bekleyen kuyruk, Accept modalında alanları düzenleyip ekleme; Decline/Snooze/Duplicate.
- tare: otomatik uygulama yok; CONF+WHY kanıt kodları, `--explain`.
- GitHub agent issue'ları: alan başına onay/red + gerekçe + güven düzeyi.
- tsk launch: atomik worktree+branch+sekme+agent+prompt; hata → bilet başlamaz, yalnız yaratılan geri alınır.
- Kopyalanacak: alan-başına karar, uygulamadan önce diff, gerekçe/güven başlığı.

## 7. Konuşma modeli maliyeti (voxtype bileti için)

| Seçenek | WER | RAM/VRAM | $/saat |
|---|---|---|---|
| whisper.cpp tiny→large | EN 13→5%; TR 36–53→8–16% | 0.27–3.9 GB | 0 |
| faster-whisper | aynı ağırlıklar | small-int8 1.5 GB | 0 |
| Parakeet-TDT | EN ~6%; **TR desteklenmez** | ~2–2.8 GB | 0 |
| Groq/OpenAI/Deepgram | turbo 12% (TR ~7–17%) | 0 | 0.04–0.36 |

Mevcut voxtype kullanımı: remote Groq large-v3, ~$0.111/ses-saati (466 kayıt, 6.21 saat,
~$0.69). Türkçe için laptop'ta whisper.cpp `medium`/`large-v3-turbo-q8_0` önerilir;
Parakeet kullanma. GPU yok → yerel GPU amortisi yok; gerekçe gizlilik/offline olur.

## 8. Bilinen sınırlar

- kv'de compare-and-swap yok: çok pencereli dispatch yarışı best-effort (`claimed`).
- Board `persist` (tmp + `mv`) ile `handback.py` (flock + `os.replace`) aynı dosyaya yazar;
  eşzamanlılıkta son yazan kazanır (lost update). Tam çözüm: board'un da aynı `.lock`
  üzerinde read-modify-write yapması.
- `agent_finished/agent_state` yalnız pencere yarısında; host bitişi `pane_exited` + poll ile görür.
- `@container` Tern CSS motorunda desteklenmez; genişlik kararı `cx.cols` ile verilir.
