# Живой прогон их Rust: типы на проводе

Дамми-крейт зависит от `luch-linux/luch-proto` (сборка офлайн, крейты из кэша):

```
cargo run --offline
```

Каждое поле — тип JSON и значение. Ниже — сообщения в форме, которую строят `luchd` (`mirror.rs`, `tv/mod.rs`, `main.rs`, `notes.rs`) и `luch-proto`

```

### hello (luch-proto::control::hello)
  app                string   "luchd/0.4.0"
  id                 string   "id-1"
  name               string   "Mac"
  t                  string   "hello"
  v                  int      0
  want               array    ["mirror","media"]

### start (luch-proto::control::start)
  audio              object   {"channels":2,"codec":"audio/opus","frame_ms":5,"rate":48000}
  mode               string   "mirror"
  t                  string   "start"
  video              object   {"codec":"video/hevc","fps":60,"height":1080,"width":1920}

### welcome (as luchd builds it)
  decoders           array    ["video/avc","video/hevc"]
  id                 string   "u"
  max                string   "3840x2160"
  model              string   "Acme"
  modes              array    ["media"]
  name               string   "TV"
  probe              bool     false
  t                  string   "welcome"
  v                  int      0

### ready
  audio_port         int      47803
  codec              string   "video/hevc"
  t                  string   "ready"
  video_port         int      47802

### stats (Android MirrorSession)
  audio_latency_ms   int      5
  decode_ms          double   4.5
  decoder            string   "c2.qti"
  dropped            int      1
  fps                int      60
  host_ms            double   3.0
  lost               int      0
  shown_seq          int      1234
  t                  string   "stats"
  thermal_headroom   double   0.8
  video_hold_ms      int      12

### pair_open
  n                  string   "deadbeef"
  round              int      1
  t                  string   "pair_open"

### pair_commit
  c                  string   "cafe"
  round              int      1
  t                  string   "pair_commit"

### probe
  at                 int      1234567
  f0                 int      2000
  f1                 int      6000
  gain               double   0.3
  gap_ms             int      500
  id                 string   "p1"
  ms                 int      200
  n                  int      4
  signal             string   "sweep"
  t                  string   "probe"

### probe_done
  id                 string   "p1"
  played             array    [100,400,700,1000]
  src                string   "timestamp"
  t                  string   "probe_done"

### media
  headers            object   {"Referer":"http://y"}
  paused             bool     false
  poster             string   "http://x/p"
  rate               double   1.0
  src                array    [{"codec":"hevc","h":2160,"mime":"video/mp4","url":"http://x/1","w":3840}]
  start              double   12.5
  subs               array    [{"id":"s1","label":"English","lang":"en","mime":"text/vtt","url":"http://x/s"}]
  t                  string   "media"
  title              string   "Film"
  via                string   "direct"

### media_state
  by                 string   "receiver"
  detail             string   ""
  dur                double   3600.0
  h                  int      2160
  live               bool     false
  pos                double   12.5
  rate               double   1.0
  sel                object   {"audio":"a0","sub":null}
  state              string   "playing"
  t                  string   "media_state"
  tracks             object   {"audio":[{"id":"a0","label":"English","lang":"en"}],"sub":[{"id":"s1","label":"English","lang":"en"}]}
  w                  int      3840

### photo
  index              int      0
  items              array    [{"mime":"image/jpeg","name":"IMG_1.jpg","url":"http://x/0"}]
  t                  string   "photo"

### reports
  items              array    [{"android":"14","app":"0.2","count":1,"details":{"audio":true,"codec":"video/hevc","decoder":"c2","fps":60,"frames_in":10,"height":1080,"lost":1,"rendered":9,"width":1920},"device":"m","hardware":"h","id":"u","kind":"crash","last_time":2,"sdk":34,"signature":"s","stack":"...","thread":"luch-video","time":1,"what":"NPE"}]
  t                  string   "reports"

### error
  code               string   "busy"
  detail             string   "a session is running"
  for                string   "mirror"
  t                  string   "error"

### input_request
  devices            array    ["keyboard","pointer"]
  t                  string   "input_request"

### input
  accept             bool     true
  area               array    [0,0,1,1]
  grant              string   "g"
  t                  string   "input"
  token              string   "t"

### ink
  color              string   "#E53935"
  do                 string   "stroke"
  id                 int      3
  points             array    [0.1,0.2,0.0,1.0]
  t                  string   "ink"
  width              double   0.004

### pointer
  t                  string   "pointer"
  x                  double   0.1235
  y                  double   1.0

### logs
  gz                 string   "H4sI"
  max_kb             int      256
  part               int      1
  parts              int      3
  t                  string   "logs"

### direct
  addr               string   "192.168.49.1"
  freq               int      5180
  pass               string   "p"
  port               int      47800
  ssid               string   "tv"
  t                  string   "direct"
  tls_port           int      47802

### start mirror (luchd as-is)
  mode               string   "mirror"
  t                  string   "start"
  video              object   {"codec":"video/hevc","fps":60,"height":1080,"width":1920}

### start audio (luchd as-is)
  audio              object   {"channels":2,"codec":"audio/opus","frame_ms":5,"rate":48000}
  mode               string   "audio"
  t                  string   "start"

### media_state (luchd as-is)
  by                 string   "receiver"
  dur                double   3600.0
  live               bool     false
  pos                double   12.5
  rate               double   1.0
  state              string   "playing"
  t                  string   "media_state"

### reports (luchd as-is)
  items              array    [{"count":1,"id":"u","kind":"crash","time":1}]
  t                  string   "reports"

### error doc_failed (luchd as-is)
  code               string   "doc_failed"
  detail             string   "no pdf"
  for                string   "doc"
  t                  string   "error"

### doc_ready (luchd as-is)
  pages              int      12
  t                  string   "doc_ready"
```
