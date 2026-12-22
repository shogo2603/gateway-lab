/* Gateway LAB — connects the app screens to Supabase (login, data, photos, location). */
(function () {
  const cfg = window.GL_CONFIG || {};
  const ok = cfg.url && cfg.key && !/xxxx/.test(cfg.url);
  const sb = ok ? supabase.createClient(cfg.url, cfg.key, { auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true } }) : null;
  let session = null;
  const $ = i => document.getElementById(i);
  const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const parent = p => p.replace(/\/[^/]+$/, '');
  const rid = () => Array.from(crypto.getRandomValues(new Uint8Array(12)), b => b.toString(36).padStart(2, '0')).join('').slice(0, 20);

  function fail(error) {
    const m = String(error?.message || error || '');
    const e = new Error(m);
    e.code = /not at office/.test(m) ? 'not_at_office' : /too large/.test(m) ? 'quota_exceeded' : /not found/.test(m) ? 'not_found' : /row-level security|not allowed|permission/.test(m) ? 'permission_denied' : 'unavailable';
    throw e;
  }

  /* ---------- live listeners ---------- */
  const listeners = new Set();
  const timers = {};
  function refresh(col) {
    clearTimeout(timers[col]);
    timers[col] = setTimeout(() => listeners.forEach(l => { if (l.col === col) l.run(); }), 250);
  }
  function refreshAll() { listeners.forEach(l => l.run()); }

  const snapDoc = (path, row) => ({ id: path.split('/').pop(), exists: !!row, data: () => row ? row.data : undefined, metadata: { fromCache: false } });

  async function fetchDoc(path) {
    const { data, error } = await sb.from('docs').select('path,data').eq('path', path).maybeSingle();
    if (error) fail(error);
    return snapDoc(path, data);
  }
  async function fetchCol(col, ord, lim) {
    const { data, error } = await sb.from('docs').select('path,data').eq('col', col).order('path', { ascending: false }).limit(1000);
    if (error) fail(error);
    let rows = data || [];
    if (ord) {
      const [f, dir] = ord, s = dir === 'desc' ? -1 : 1;
      rows = rows.slice().sort((a, b) => { const x = a.data?.[f], y = b.data?.[f]; return x === y ? 0 : (x > y ? s : -s); });
    }
    if (lim) rows = rows.slice(0, lim);
    return { docs: rows.map(r => snapDoc(r.path, r)), size: rows.length, empty: !rows.length, metadata: { fromCache: false } };
  }
  function listen(col, run, cb, err) {
    const l = { col, run: () => run().then(cb, e => err && err(e)) };
    listeners.add(l); l.run();
    return () => listeners.delete(l);
  }

  function docRef(path) {
    return {
      id: path.split('/').pop(), path,
      get: () => fetchDoc(path),
      async set(data) {
        const { error } = await sb.from('docs').upsert({ path, data }, { onConflict: 'path' });
        if (error) fail(error); refresh(parent(path));
      },
      async update(patch) {
        const { error } = await sb.rpc('doc_merge', { p_path: path, p_patch: patch });
        if (error) fail(error); refresh(parent(path));
      },
      async delete() {
        const { error } = await sb.from('docs').delete().eq('path', path);
        if (error) fail(error); refresh(parent(path));
      },
      onSnapshot: (cb, err) => listen(parent(path), () => fetchDoc(path), cb, err),
    };
  }
  function colRef(col, ord, lim) {
    return {
      path: col,
      doc: id => docRef(col + '/' + (id || rid())),
      orderBy: (f, dir = 'asc') => colRef(col, [f, dir], lim),
      limit: n => colRef(col, ord, n),
      get: () => fetchCol(col, ord, lim),
      async add(data) { const r = docRef(col + '/' + rid()); await r.set(data); return r; },
      onSnapshot: (cb, err) => listen(col, () => fetchCol(col, ord, lim), cb, err),
    };
  }
  const db = { doc: docRef, collection: c => colRef(c) };

  /* ---------- photos (stored as private records, only the person + staff can see) ---------- */
  const imgCache = {}, imgWant = new Set();
  let imgT = null;
  const BLANK = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==';
  function img(id) {
    if (!id) return '';
    if (/^data:|^https?:/.test(id)) return id;
    if (imgCache[id]) return imgCache[id];
    if (!(id in imgCache)) { imgWant.add(id); clearTimeout(imgT); imgT = setTimeout(loadImgs, 30); }
    return BLANK;
  }
  async function loadImgs() {
    const ids = [...imgWant]; imgWant.clear();
    ids.forEach(i => imgCache[i] = '');
    for (let i = 0; i < ids.length; i += 20) {
      const part = ids.slice(i, i + 20);
      const { data } = await sb.from('docs').select('path,data').in('path', part.map(x => 'photos/' + x));
      (data || []).forEach(r => imgCache[r.path.slice(7)] = r.data?.img || '');
    }
    if (ids.some(i => imgCache[i])) GL.onImg && GL.onImg();
  }
  const toDataURL = b => new Promise((r, j) => { const f = new FileReader(); f.onload = () => r(f.result); f.onerror = j; f.readAsDataURL(b); });
  const assets = {
    async upload(blob) {
      const id = rid(), url = await toDataURL(blob);
      const { error } = await sb.from('docs').upsert({ path: 'photos/' + id, data: { uid: session.user.id, img: url, at: Date.now() } }, { onConflict: 'path' });
      if (error) fail(error);
      imgCache[id] = url; return { id };
    },
  };

  /* ---------- small helpers that replace Claude-only features ---------- */
  const tts = 'speechSynthesis' in window ? {
    speak(text, o = {}) {
      return new Promise(r => {
        speechSynthesis.cancel();
        const u = new SpeechSynthesisUtterance(text);
        u.lang = (o.language || 'en') === 'en' ? 'en-US' : o.language; u.rate = o.rate || 1;
        const v = speechSynthesis.getVoices().find(v => v.lang && v.lang.startsWith('en'));
        if (v) u.voice = v;
        u.onend = u.onerror = r; speechSynthesis.speak(u);
      });
    },
  } : null;
  const downloads = {
    async save({ filename, data }) {
      const a = document.createElement('a'); a.href = URL.createObjectURL(data); a.download = filename;
      document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 10000);
    },
  };
  const user = {
    id: async () => session?.user?.id || null,
    isOwner: async () => { const { data, error } = await sb.rpc('gl_am_owner'); if (error) return false; return !!data; },
    can: async () => true,
    me: async () => ({ name: session?.user?.user_metadata?.name || '' }),
  };

  /* ---------- location ---------- */
  function locate(timeout = 15000) {
    return new Promise(res => {
      if (!navigator.geolocation) return res({ error: 'none' });
      navigator.geolocation.getCurrentPosition(
        p => res({ lat: +p.coords.latitude.toFixed(6), lng: +p.coords.longitude.toFixed(6), acc: Math.round(p.coords.accuracy) }),
        e => res({ error: e.code === 1 ? 'denied' : 'fail' }),
        { enableHighAccuracy: true, timeout, maximumAge: 30000 });
    });
  }
  function dist(a, b) {
    const R = 6371000, r = x => x * Math.PI / 180, dLat = r(b.lat - a.lat), dLng = r(b.lng - a.lng);
    const h = Math.sin(dLat / 2) ** 2 + Math.cos(r(a.lat)) * Math.cos(r(b.lat)) * Math.sin(dLng / 2) ** 2;
    return Math.round(2 * R * Math.asin(Math.sqrt(h)));
  }

  /* ---------- login screen ---------- */
  function loginScreen(msg) {
    document.querySelectorAll('.view').forEach(v => v.classList.remove('on'));
    const tabs = $('tabs'); if (tabs) tabs.style.display = 'none';
    const g = $('gate'); g.style.display = 'block';
    const mb = $('meBox'); if (mb) mb.textContent = '';
    let signup = false;
    const draw = (note = '') => {
      g.innerHTML = `<div class="card" style="margin-top:24px">
        <div style="text-align:center"><img src="mark.png" alt="" style="width:72px"><h2 style="margin:6px 0 2px">オフィス留学</h2>
        <p class="note" style="margin:0 0 12px">${signup ? 'はじめての人は、ここで登録します' : 'メールアドレスとパスワードでログイン'}</p></div>
        <form id="glLogin">
          ${signup ? '<label for="glName">なまえ（ニックネームでOK）</label><input id="glName" autocomplete="nickname" required>' : ''}
          <label for="glEmail">メールアドレス</label><input id="glEmail" type="email" autocomplete="email" required>
          <label for="glPw">パスワード（8文字以上）</label><input id="glPw" type="password" autocomplete="${signup ? 'new-password' : 'current-password'}" minlength="8" required>
          ${note ? `<p class="note" style="color:#c0392b">${note}</p>` : ''}
          <button class="pri" style="width:100%;margin-top:12px" id="glGo">${signup ? '登録する' : 'ログイン'}</button>
        </form>
        <p style="text-align:center;margin:14px 0 0"><a href="#" id="glSwap">${signup ? 'もう登録している人はこちら（ログイン）' : 'はじめての人はこちら（登録）'}</a></p>
        <p class="note" style="text-align:center">パスワードを忘れたときは、スタッフに連絡してください。</p></div>`;
      $('glSwap').onclick = e => { e.preventDefault(); signup = !signup; draw(); };
      $('glLogin').onsubmit = async e => {
        e.preventDefault();
        const btn = $('glGo'); btn.disabled = true; btn.textContent = 'お待ちください…';
        const email = $('glEmail').value.trim(), password = $('glPw').value;
        try {
          if (signup) {
            const { data, error } = await sb.auth.signUp({ email, password, options: { data: { name: $('glName').value.trim() } } });
            if (error) throw error;
            if (!data.session) { g.innerHTML = '<div class="card" style="margin-top:24px;text-align:center"><h2>メールを確認してください</h2><p>届いたメールのリンクを押すと、登録が終わります。</p></div>'; return; }
          } else {
            const { error } = await sb.auth.signInWithPassword({ email, password });
            if (error) throw error;
          }
          location.reload();
        } catch (er) {
          const m = String(er?.message || '');
          draw(/Invalid login/i.test(m) ? 'メールアドレスかパスワードがちがいます。'
            : /already registered|already been registered/i.test(m) ? 'このメールアドレスは登録ずみです。ログインしてください。'
            : /Password/i.test(m) ? 'パスワードは8文字以上にしてください。'
            : /rate limit/i.test(m) ? '少し時間をおいて、もう一度ためしてください。'
            : 'うまくいきませんでした。電波を確認して、もう一度。');
        }
      };
    };
    draw(msg);
  }

  async function start(boot) {
    if (!sb) { const g = $('gate'); g.style.display = 'block'; g.innerHTML = '<div class="card" style="margin-top:30px;text-align:center"><h2>準備中</h2><p>config.js にSupabaseの設定が入っていません。</p></div>'; return; }
    const { data } = await sb.auth.getSession();
    session = data.session;
    if (!session) return loginScreen();
    sb.auth.onAuthStateChange((ev, s) => { if (ev === 'SIGNED_OUT') location.reload(); if (s) session = s; });
    try {
      sb.channel('docs').on('postgres_changes', { event: '*', schema: 'public', table: 'docs' }, p => {
        const path = p.new?.path || p.old?.path; if (path) refresh(parent(path));
      }).subscribe();
    } catch { }
    setInterval(() => { if (document.visibilityState === 'visible') refreshAll(); }, 45000);
    document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') refreshAll(); });
    boot();
  }
  async function logout() { await sb.auth.signOut(); location.reload(); }

  window.claude = {
    use: async name => ({ db, user, assets, tts, downloads }[name] || null),
  };
  window.GL = { start, logout, img, locate, dist, onImg: null, get email() { return session?.user?.email || ''; } };
})();
