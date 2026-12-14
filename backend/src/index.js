// Soi Gia That - backend canh gia 24/7 tren Cloudflare Workers.
//
// Kien truc:
// - App iOS gui link san pham toi POST /soi-gia de lay du lieu chuan hoa.
// - App dong bo danh sach theo doi toi POST /watch.
// - Cron Trigger chay moi 15 phut, ke ca khi dien thoai tat app.
// - Du lieu gia lay tu DATA_PROVIDER_URL: API affiliate chinh thuc hoac
//   API du lieu ben thu ba co giay phep. Backend nay khong cao Shopee/TikTok
//   va khong dung endpoint noi bo bi reverse-engineer.
// - API key nam trong Cloudflare Secrets, khong nam trong IPA.

const CACHE_MINUTES = 10;
const CHECK_INTERVAL_MINUTES = 15;
const MAX_CHECKS_PER_RUN = 50;

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);

    if (request.method === "GET" && url.pathname === "/health") {
      return json({ ok: true, service: "soigia-backend", time: new Date().toISOString() });
    }

    if (request.method === "POST" && url.pathname === "/soi-gia") {
      const body = await readJSON(request);
      if (!body?.url) return json({ error: "missing_url" }, 400);
      try {
        const result = await getProductData(env, body.url, body.platform || "Khác");
        return json(result);
      } catch (error) {
        return providerError(error);
      }
    }

    if (request.method === "POST" && url.pathname === "/seeding/analyze") {
      const body = await readJSON(request);
      if (!body?.url) return json({ error: "missing_url", message: "Thieu URL san pham TikTok Shop." }, 400);
      try {
        const result = await analyzeSeedingFromURL(env, body.url, body.region || "VN", body.reviewPages || 5);
        return json(result);
      } catch (error) {
        if (error?.code === "provider_not_configured") {
          return json({
            error: "provider_not_configured",
            message: "Backend chua cau hinh TIKTOK_DATA_API_KEY. Dang ky API du lieu TikTok Shop (vi du Scavio, co goi dung thu mien phi), lay API key roi them vao Cloudflare Secrets."
          }, 501);
        }
        return json({ error: "seeding_analyze_failed", message: String(error?.message || error) }, 502);
      }
    }

    if (request.method === "POST" && url.pathname === "/watch") {
      const body = await readJSON(request);
      if (!body?.deviceId || !body?.url) {
        return json({ error: "missing_device_or_url" }, 400);
      }
      await env.DB.prepare(
        `INSERT INTO watches
           (device_id, device_token, url, platform, target_price, created_at)
         VALUES (?, ?, ?, ?, ?, ?)
         ON CONFLICT(device_id, url) DO UPDATE SET
           device_token = excluded.device_token,
           platform = excluded.platform,
           target_price = excluded.target_price`
      ).bind(
        String(body.deviceId),
        body.deviceToken ? String(body.deviceToken) : null,
        String(body.url),
        String(body.platform || "Khác"),
        numberOrNull(body.targetPrice),
        new Date().toISOString()
      ).run();
      return json({ ok: true });
    }

    if (request.method === "GET" && url.pathname === "/watches") {
      const deviceId = url.searchParams.get("deviceId");
      if (!deviceId) return json({ error: "missing_device" }, 400);
      const { results } = await env.DB.prepare(
        `SELECT url, platform, target_price, last_price, last_checked_at
           FROM watches WHERE device_id = ? ORDER BY created_at DESC`
      ).bind(deviceId).all();
      return json({ watches: results });
    }

    if (request.method === "GET" && url.pathname === "/history") {
      const productURL = url.searchParams.get("url");
      if (!productURL) return json({ error: "missing_url" }, 400);
      const hash = await sha256(normalizeURL(productURL));
      const { results } = await env.DB.prepare(
        `SELECT final_price, checked_at FROM snapshots
          WHERE url_hash = ? ORDER BY checked_at DESC LIMIT 200`
      ).bind(hash).all();
      return json({ history: results.reverse() });
    }

    // Du phong khi khong dung Cron Trigger cua Cloudflare:
    // GitHub Actions goi endpoint nay moi 15 phut kem secret.
    if (request.method === "POST" && url.pathname === "/cron/check") {
      if (!env.CRON_SECRET || request.headers.get("x-cron-secret") !== env.CRON_SECRET) {
        return json({ error: "unauthorized" }, 401);
      }
      const summary = await checkDueWatches(env);
      return json({ ok: true, ...summary });
    }

    return json({ error: "not_found" }, 404);
  },

  async scheduled(event, env, ctx) {
    ctx.waitUntil(checkDueWatches(env));
  }
};

async function checkDueWatches(env) {
  const cutoff = new Date(Date.now() - CHECK_INTERVAL_MINUTES * 60_000).toISOString();
  const { results } = await env.DB.prepare(
    `SELECT * FROM watches
      WHERE last_checked_at IS NULL OR last_checked_at < ?
      ORDER BY COALESCE(last_checked_at, created_at) ASC
      LIMIT ?`
  ).bind(cutoff, MAX_CHECKS_PER_RUN).all();

  let checked = 0;
  let alerts = 0;
  let failed = 0;

  for (const watch of results) {
    try {
      const data = await getProductData(env, watch.url, watch.platform, true);
      const finalPrice = finalPriceOf(data);
      const oldPrice = watch.last_price;
      const reachedTarget =
        watch.target_price != null && finalPrice != null && finalPrice <= watch.target_price;
      const dropped =
        oldPrice != null && finalPrice != null && finalPrice < oldPrice * 0.99;

      await env.DB.prepare(
        `UPDATE watches SET last_price = ?, last_checked_at = ? WHERE id = ?`
      ).bind(finalPrice, new Date().toISOString(), watch.id).run();
      checked += 1;

      if (reachedTarget || dropped) {
        alerts += 1;
        await sendAlert(env, watch, data, oldPrice, finalPrice, reachedTarget);
      }
    } catch (error) {
      failed += 1;
      console.error("check failed", watch.url, String(error));
    }
  }

  return { checked, alerts, failed, due: results.length };
}

async function getProductData(env, productURL, platform, forceRefresh = false) {
  const normalized = normalizeURL(productURL);
  const hash = await sha256(normalized);

  if (!forceRefresh) {
    const cached = await env.DB.prepare(
      `SELECT data_json, checked_at FROM snapshots
        WHERE url_hash = ? ORDER BY checked_at DESC LIMIT 1`
    ).bind(hash).first();
    if (cached) {
      const ageMs = Date.now() - Date.parse(cached.checked_at);
      if (ageMs < CACHE_MINUTES * 60_000) {
        return { ...JSON.parse(cached.data_json), cached: true };
      }
    }
  }

  const data = await fetchFromProvider(env, productURL, platform);
  const checkedAt = new Date().toISOString();
  const result = {
    ...data,
    checkedAt,
    source: data.source || env.DATA_PROVIDER_NAME || "Backend Soi Giá Thật"
  };

  await env.DB.prepare(
    `INSERT INTO snapshots (url_hash, url, platform, final_price, data_json, checked_at)
     VALUES (?, ?, ?, ?, ?, ?)`
  ).bind(
    hash,
    normalized,
    platform,
    finalPriceOf(result),
    JSON.stringify(result),
    checkedAt
  ).run();

  return result;
}

async function fetchFromProvider(env, productURL, platform) {
  if (!env.DATA_PROVIDER_URL) {
    const error = new Error("provider_not_configured");
    error.code = "provider_not_configured";
    throw error;
  }

  const response = await fetch(env.DATA_PROVIDER_URL, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      ...(env.DATA_PROVIDER_API_KEY
        ? { authorization: `Bearer ${env.DATA_PROVIDER_API_KEY}` }
        : {})
    },
    body: JSON.stringify({ url: productURL, platform })
  });

  if (!response.ok) {
    const error = new Error(`provider_http_${response.status}`);
    error.code = "provider_error";
    throw error;
  }

  const data = await response.json();
  // Chuan hoa mot so ten truong pho bien tu cac API du lieu.
  return {
    title: data.title ?? data.name ?? data.productName,
    price: numberOrNull(data.price ?? data.currentPrice),
    shippingFee: numberOrNull(data.shippingFee ?? data.shipping_fee ?? 0),
    voucher: numberOrNull(data.voucher ?? data.discount ?? 0),
    soldCount: integerOrNull(data.soldCount ?? data.sold ?? data.sales),
    rating: numberOrNull(data.rating ?? data.ratingStar),
    reviewCount: integerOrNull(data.reviewCount ?? data.reviewsCount),
    shopName: data.shopName ?? data.shop_name ?? data.sellerName,
    isMall: Boolean(data.isMall ?? data.is_mall ?? data.officialStore),
    shopAgeMonths: integerOrNull(data.shopAgeMonths),
    shopRating: numberOrNull(data.shopRating),
    responseRate: numberOrNull(data.responseRate),
    reviews: Array.isArray(data.reviews) ? data.reviews.map(String) : undefined,
    source: data.source
  };
}

async function sendAlert(env, watch, data, oldPrice, finalPrice, reachedTarget) {
  const title = reachedTarget ? "Đã đạt giá mục tiêu" : "Giá vừa giảm";
  const body = `${data.title || watch.url}: ${formatMoney(oldPrice)} → ${formatMoney(finalPrice)}`;

  if (env.WEBHOOK_URL) {
    await fetch(env.WEBHOOK_URL, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ title, body, url: watch.url, oldPrice, finalPrice })
    }).catch(() => {});
  }

  if (watch.device_token && env.APNS_KEY_ID && env.APNS_TEAM_ID &&
      env.APNS_PRIVATE_KEY && env.APNS_BUNDLE_ID) {
    await sendAPNs(env, watch.device_token, title, body).catch((error) => {
      console.error("apns failed", String(error));
    });
  }
}

// APNs token-based authentication (ES256 JWT), khong can thu vien ngoai.
async function sendAPNs(env, deviceToken, title, body) {
  const now = Math.floor(Date.now() / 1000);
  const header = base64URL(JSON.stringify({ alg: "ES256", kid: env.APNS_KEY_ID }));
  const payload = base64URL(JSON.stringify({ iss: env.APNS_TEAM_ID, iat: now }));
  const signingInput = `${header}.${payload}`;

  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToArrayBuffer(env.APNS_PRIVATE_KEY),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"]
  );
  const signature = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    new TextEncoder().encode(signingInput)
  );
  const jwt = `${signingInput}.${base64URLBytes(new Uint8Array(signature))}`;
  const host = env.APNS_ENVIRONMENT === "production"
    ? "api.push.apple.com"
    : "api.sandbox.push.apple.com";

  const response = await fetch(`https://${host}/3/device/${deviceToken}`, {
    method: "POST",
    headers: {
      authorization: `bearer ${jwt}`,
      "apns-topic": env.APNS_BUNDLE_ID,
      "apns-push-type": "alert",
      "content-type": "application/json"
    },
    body: JSON.stringify({
      aps: { alert: { title, body }, sound: "default" }
    })
  });
  if (!response.ok) throw new Error(`apns_http_${response.status}`);
}

function finalPriceOf(data) {
  if (data.price == null) return null;
  return Math.max(data.price + (data.shippingFee || 0) - (data.voucher || 0), 0);
}

function normalizeURL(value) {
  try {
    const url = new URL(value);
    url.hash = "";
    for (const key of [...url.searchParams.keys()]) {
      if (key.startsWith("utm_") || key === "sp_atk" || key === "xptdk") {
        url.searchParams.delete(key);
      }
    }
    return url.toString();
  } catch {
    return String(value).trim();
  }
}

async function sha256(value) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function pemToArrayBuffer(pem) {
  const base64 = pem.replace(/-----BEGIN PRIVATE KEY-----/g, "")
    .replace(/-----END PRIVATE KEY-----/g, "")
    .replace(/\s/g, "");
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  return bytes.buffer;
}

function base64URL(value) {
  return base64URLBytes(new TextEncoder().encode(value));
}

function base64URLBytes(bytes) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function numberOrNull(value) {
  if (value == null || value === "") return null;
  const number = Number(value);
  return Number.isFinite(number) ? number : null;
}

function integerOrNull(value) {
  const number = numberOrNull(value);
  return number == null ? null : Math.round(number);
}

function formatMoney(value) {
  if (value == null) return "chưa rõ";
  return `${Math.round(value).toLocaleString("vi-VN")}đ`;
}

async function readJSON(request) {
  try {
    return await request.json();
  } catch {
    return null;
  }
}

function providerError(error) {
  if (error?.code === "provider_not_configured") {
    return json({
      error: "provider_not_configured",
      message: "Backend chưa cấu hình DATA_PROVIDER_URL. Hãy nối API affiliate chính thức hoặc API dữ liệu có giấy phép."
    }, 501);
  }
  return json({ error: "provider_error", message: String(error?.message || error) }, 502);
}

function json(value, status = 200) {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" }
  });
}

// --- Soi seeding TikTok Shop tu URL ---
// Dung API du lieu ben thu ba (mac dinh Scavio) vi API chinh thuc cua
// TikTok Shop chi doc duoc shop da uy quyen, Research API chi cho EU/hoc thuat.
// Can cau hinh secret: TIKTOK_DATA_API_KEY
// Tuy chon: TIKTOK_DATA_API_BASE (mac dinh https://api.scavio.dev)

async function analyzeSeedingFromURL(env, productURL, region = "VN", reviewPages = 5) {
  if (!env.TIKTOK_DATA_API_KEY) {
    const error = new Error("tiktok_data_api_not_configured");
    error.code = "provider_not_configured";
    throw error;
  }
  const base = (env.TIKTOK_DATA_API_BASE || "https://api.scavio.dev").replace(/\/$/, "");
  const call = async (path, body) => {
    const response = await fetch(`${base}${path}`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${env.TIKTOK_DATA_API_KEY}`,
        "x-api-key": env.TIKTOK_DATA_API_KEY
      },
      body: JSON.stringify(body)
    });
    if (!response.ok) throw new Error(`tiktok_data_http_${response.status}`);
    const payload = await response.json();
    return payload.data ?? payload;
  };

  // 1) Resolve share link -> product_id. Neu URL da chua id dai thi dung luon.
  let productId = extractProductId(productURL);
  if (!productId) {
    const resolved = await call("/api/v1/tiktok-shop/resolve", { url: productURL });
    productId = String(resolved.product_id ?? resolved.productId ?? resolved.id ?? "");
  }
  if (!productId) throw new Error("product_id_not_found");

  // 2) Chi tiet san pham + nhieu trang review.
  const product = await call("/api/v1/tiktok-shop/product", {
    product_id: productId,
    region
  }).catch(() => ({}));

  const reviews = [];
  let starDistribution = null;
  let cursor = undefined;
  const pages = Math.min(Math.max(Number(reviewPages) || 5, 1), 10);
  for (let page = 0; page < pages; page += 1) {
    const data = await call("/api/v1/tiktok-shop/product/reviews", {
      product_id: productId,
      region,
      ...(cursor ? { cursor } : {})
    });
    const list = data.reviews ?? data.items ?? data.list ?? [];
    if (Array.isArray(list)) reviews.push(...list);
    starDistribution = starDistribution || data.star_distribution || data.rating_distribution || data.distribution || null;
    cursor = data.next_cursor ?? data.cursor ?? undefined;
    if (!cursor || !list.length) break;
  }

  const ratingValue = numberOrNull(product.rating?.score ?? product.rating ?? product.rating_score);
  const reviewCount = integerOrNull(product.rating?.review_count ?? product.review_count ?? product.reviewCount);
  const soldCount = integerOrNull(product.sold_count ?? product.soldCount ?? product.units_sold);

  const fiveStarPercent = percentFromDistribution(starDistribution, reviews);
  const photoVideoPercent = percentOf(reviews, (r) =>
    (Array.isArray(r.images) && r.images.length > 0) ||
    (Array.isArray(r.photos) && r.photos.length > 0) ||
    Boolean(r.video || r.video_url)
  );
  const recentReviewPercent = percentOf(reviews, (r) => {
    const time = reviewTimeMs(r);
    return time != null && Date.now() - time <= 7 * 24 * 60 * 60 * 1000;
  });
  const newAccountPercent = percentOf(reviews, (r) => {
    const name = String(r.reviewer_name ?? r.username ?? r.user_name ?? "");
    const hasAvatar = Boolean(r.reviewer_avatar ?? r.avatar ?? r.user_avatar);
    return !hasAvatar || /^[a-z]*\d{4,}$/i.test(name.replace(/\s/g, ""));
  }, true);

  return {
    title: product.title ?? product.name ?? null,
    shopName: product.shop?.shop_name ?? product.shop_name ?? null,
    productId,
    soldCount,
    reviewCount,
    rating: ratingValue,
    fiveStarPercent,
    photoVideoPercent,
    newAccountPercent,
    recentReviewPercent,
    reviews: reviews.map((r) => {
      const star = numberOrNull(r.rating ?? r.star ?? r.review_rating);
      const text = String(r.text ?? r.review_text ?? r.content ?? "").replace(/\s+/g, " ").trim();
      return star != null ? `${Math.round(star)}| ${text}` : text;
    }).filter(Boolean),
    sampleReviewCount: reviews.length,
    source: env.TIKTOK_DATA_API_NAME || "Scavio TikTok Shop API"
  };
}

function extractProductId(value) {
  const match = String(value).match(/(?:pdp\/|product\/|item\/)?(\d{15,22})(?:[/?#]|$)/);
  return match ? match[1] : null;
}

function percentOf(list, predicate, onlyIfAnySignal = false) {
  if (!Array.isArray(list) || list.length === 0) return null;
  const count = list.filter(predicate).length;
  if (onlyIfAnySignal && count === 0) return null;
  return Math.round((count / list.length) * 1000) / 10;
}

function percentFromDistribution(distribution, reviews) {
  if (distribution && typeof distribution === "object") {
    const five = Number(distribution["5"] ?? distribution.five_star ?? distribution.five ?? 0);
    const total = ["1", "2", "3", "4", "5"]
      .reduce((sum, key) => sum + Number(distribution[key] ?? 0), 0) ||
      Number(distribution.total ?? 0);
    if (five > 0 && total > 0) return Math.round((five / total) * 1000) / 10;
  }
  return percentOf(reviews, (r) => Number(r.rating ?? r.star ?? r.review_rating) >= 5);
}

function reviewTimeMs(review) {
  const raw = review.created_at ?? review.create_time ?? review.review_time_ms ?? review.time ?? review.date;
  if (raw == null) return null;
  const numeric = Number(raw);
  if (Number.isFinite(numeric) && numeric > 0) {
    return numeric < 10_000_000_000 ? numeric * 1000 : numeric;
  }
  const parsed = Date.parse(String(raw));
  return Number.isFinite(parsed) ? parsed : null;
}
