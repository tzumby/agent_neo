// Photos attached to a message (docs/photos.md). Each one is shrunk and
// re-encoded here, before it leaves the device: a JPEG the model reads
// without resizing it again, about 1,600 tokens, and none of the camera's
// metadata (where it was taken) goes along. Then it's uploaded, and the
// message names it by id.

/** The most photos one message takes (agentd's photos::PER_MESSAGE). */
export const PER_MESSAGE = 8;
/** Claude reads an image up to this long side and area without shrinking it. */
const LONG_SIDE = 1568;
const AREA = 1_150_000;
const QUALITY = 0.85;

/** The size a photo is sent at: within LONG_SIDE and AREA, never enlarged. */
export function fitWithin(width, height) {
  if (!(width > 0 && height > 0)) return { width: 0, height: 0 };
  const scale = Math.min(1, LONG_SIDE / Math.max(width, height), Math.sqrt(AREA / (width * height)));
  // Down, so the area stays within it.
  return { width: Math.max(1, Math.floor(width * scale)), height: Math.max(1, Math.floor(height * scale)) };
}

/** Whether the chat's model sees photos (agentd's `photo_models`; none on an older desktop). */
export function modelSeesPhotos(status) {
  const models = status?.photo_models;
  return Array.isArray(models) && models.includes(status?.settings?.model);
}

/** Whether this desktop takes photos at all (agentd 0.31.0 on). */
export function desktopTakesPhotos(status) {
  return Array.isArray(status?.photo_models);
}

/** A file the person picked, pasted or dropped, as the JPEG to upload. */
export async function shrink(file) {
  let bitmap;
  try {
    bitmap = await createImageBitmap(file, { imageOrientation: "from-image" });
  } catch {
    throw new Error(`Couldn't read ${file.name || "that image"}: send a JPEG, PNG or HEIC photo.`);
  }
  const { width, height } = fitWithin(bitmap.width, bitmap.height);
  const canvas = document.createElement("canvas");
  canvas.width = width;
  canvas.height = height;
  const context = canvas.getContext("2d");
  // A PNG's transparency on white, as JPEG has none.
  context.fillStyle = "#fff";
  context.fillRect(0, 0, width, height);
  context.drawImage(bitmap, 0, 0, width, height);
  bitmap.close?.();
  const blob = await new Promise((resolve) => canvas.toBlob(resolve, "image/jpeg", QUALITY));
  if (!blob) throw new Error(`Couldn't prepare ${file.name || "that image"}.`);
  return blob;
}

/** The image files among what was pasted or dropped. */
export function imageFiles(list) {
  return [...(list || [])].filter((file) => file && typeof file.type === "string" && file.type.startsWith("image/"));
}

/** A photo's address on the desktop. */
export function photoUrl(id) {
  return `/api/v1/images/${encodeURIComponent(id)}`;
}

/** Only ids agentd makes (32 hex digits): anything else is dropped. */
export function photoIds(value) {
  return Array.isArray(value) ? value.filter((id) => typeof id === "string" && /^[0-9a-f]{32}$/i.test(id)) : [];
}
