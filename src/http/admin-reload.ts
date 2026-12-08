/**
 * Authenticated page-reload endpoint.
 */
import type { Router } from "express";

import { adminPasswordsMatch } from "@/platform/auth";
import type { NavigationCacheMode } from "@/config";
import { getBearerToken, parseOptionalCacheMode, readJsonObject } from "@/http/utils";
import { error } from "@/platform/logger";

export type ReloadRequest = {
	cache?: NavigationCacheMode;
};

type ReloadHandler = (request: ReloadRequest) => Promise<void>;

/** Register the authenticated page-reload endpoint. */
export function registerAdminReloadEndpoint(router: Router, password: string, reload: ReloadHandler): void {
	router.post("/reload", async (request, response) => {
		const token = getBearerToken(request);
		if (!token || !adminPasswordsMatch(token, password)) {
			response.status(401).json({ error: "unauthorized" });
			return;
		}

		let payload: ReloadRequest;
		try {
			const body = readJsonObject(request);
			payload = { cache: parseOptionalCacheMode(body.cache) };
		} catch (parseError) {
			const message =
				parseError instanceof SyntaxError
					? "invalid JSON body"
					: parseError instanceof Error
						? parseError.message
						: "invalid request body";
			response.status(400).json({ error: message });
			return;
		}

		try {
			await reload(payload);
			response.json({ status: "ok", cache: payload.cache ?? null });
		} catch (reloadError) {
			error("Page reload failed", reloadError);
			response.status(503).json({
				error: reloadError instanceof Error ? reloadError.message : String(reloadError),
			});
		}
	});
}
