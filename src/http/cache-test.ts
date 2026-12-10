/**
 * Public cache-testing payloads for the control server static demo page.
 */
import type { Router } from "express";

/** Monotonic counter included in each freshly generated payload response. */
let cacheTestPayloadSequence = 0;

/** Register the cacheable JSON endpoint used by `/cache-test.html`. */
export function registerCacheTestEndpoint(router: Router): void {
	router.get("/cache-test/payload.json", (_request, response) => {
		cacheTestPayloadSequence += 1;
		response.set("Cache-Control", "public, max-age=3600");
		response.json({
			sequence: cacheTestPayloadSequence,
			issuedAt: new Date().toISOString(),
		});
	});
}