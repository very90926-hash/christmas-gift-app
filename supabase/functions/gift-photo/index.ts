import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
const hex = (bytes: ArrayBuffer) => Array.from(new Uint8Array(bytes)).map((b) => b.toString(16).padStart(2, "0")).join("");
async function sha256(value: string) { return hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value))); }

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  try {
    const url = Deno.env.get("SUPABASE_URL");
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!url || !serviceKey) return json({ error: "Server environment is not configured" }, 500);
    const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const contentType = req.headers.get("content-type") || "";
    let body: Record<string, unknown>;
    let file: File | null = null;
    if (contentType.includes("multipart/form-data")) {
      const form = await req.formData();
      body = Object.fromEntries(["action", "room_code", "player_id", "player_token", "host_token"].map((k) => [k, form.get(k)]));
      const candidate = form.get("file"); if (candidate instanceof File) file = candidate;
    } else { body = await req.json(); }
    const action = String(body.action || "");
    const roomCode = String(body.room_code || "").trim().toUpperCase();
    if (!roomCode) return json({ error: "Missing room_code" }, 400);
    const { data: room, error: roomError } = await admin.from("v3_rooms").select("id,room_code,host_token_hash").eq("room_code", roomCode).maybeSingle();
    if (roomError) throw roomError;
    if (!room) return json({ error: "Room not found" }, 404);
    const playerId = String(body.player_id || "");
    const playerToken = String(body.player_token || "");
    const hostToken = String(body.host_token || "");
    let authorized = false;
    if (hostToken) authorized = room.host_token_hash === await sha256(hostToken);
    else if (playerId && playerToken) {
      const { data: player, error } = await admin.from("v3_players").select("id,room_id,player_token_hash,is_active").eq("id", playerId).eq("room_id", room.id).maybeSingle();
      if (error) throw error;
      authorized = !!player && player.is_active && player.player_token_hash === await sha256(playerToken);
    }
    if (!authorized) return json({ error: "Room identity verification failed" }, 401);
    if (action === "upload") {
      if (!playerId || !file) return json({ error: "Missing player or image file" }, 400);
      if (file.size <= 0 || file.size > 1024 * 1024) return json({ error: "Image must be 1 MB or smaller" }, 413);
      if (!["image/jpeg", "image/webp", "image/png"].includes(file.type)) return json({ error: "Only JPEG, WebP or PNG images are accepted" }, 415);
      const ext = file.type === "image/png" ? "png" : file.type === "image/webp" ? "webp" : "jpg";
      const path = room.id + "/" + playerId + "." + ext;
      const { error: uploadError } = await admin.storage.from("gift-photos").upload(path, file, { upsert: true, contentType: file.type, cacheControl: "3600" });
      if (uploadError) throw uploadError;
      const { error: updateError } = await admin.from("v3_players").update({ gift_photo_path: path }).eq("id", playerId).eq("room_id", room.id);
      if (updateError) throw updateError;
      return json({ success: true, player_id: playerId, path });
    }
    if (action === "signed_urls") {
      const { data: players, error } = await admin.from("v3_players").select("id,gift_photo_path").eq("room_id", room.id).eq("is_active", true).not("gift_photo_path", "is", null);
      if (error) throw error;
      const rows = (players || []).filter((p) => p.gift_photo_path);
      if (!rows.length) return json({ photos: {} });
      const { data: signed, error: signError } = await admin.storage.from("gift-photos").createSignedUrls(rows.map((p) => p.gift_photo_path), 3600);
      if (signError) throw signError;
      const byPath = new Map((signed || []).map((item) => [item.path, item.signedUrl]));
      const photos: Record<string, string> = {};
      rows.forEach((p) => { const signedUrl = byPath.get(p.gift_photo_path); if (signedUrl) photos[p.id] = signedUrl; });
      return json({ photos });
    }
    return json({ error: "Unsupported action" }, 400);
  } catch (error) { console.error("gift-photo error", error); return json({ error: error instanceof Error ? error.message : "Unexpected server error" }, 500); }
});
