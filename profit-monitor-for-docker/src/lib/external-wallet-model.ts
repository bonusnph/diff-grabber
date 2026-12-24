import type { ExternalWallet } from './types.js';

export const EXTERNAL_WALLET_NAME_MAX = 40;

export function roundMoney(value: number): number {
	return Math.round(value * 100) / 100;
}

export function createWalletId(): string {
	if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
		return crypto.randomUUID();
	}
	return `wallet-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

export function defaultWalletName(index: number): string {
	return `Wallet #${index}`;
}

export function defaultExternalWallet(index = 1): ExternalWallet {
	return { id: createWalletId(), name: defaultWalletName(index), balance: 0, updated_at: '' };
}

export function defaultExternalWallets(): ExternalWallet[] {
	return [defaultExternalWallet(1)];
}

function isUnsetWalletName(name: string): boolean {
	return !name || name === 'Wallet';
}

export function normalizeExternalWallet(raw: unknown, index = 1): ExternalWallet {
	const fallback = defaultExternalWallet(index);
	if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return fallback;
	const value = raw as Record<string, unknown>;
	const id = typeof value.id === 'string' && value.id.trim() ? value.id.trim() : fallback.id;
	const rawName = typeof value.name === 'string' ? value.name.trim().slice(0, EXTERNAL_WALLET_NAME_MAX) : '';
	const balanceRaw = typeof value.balance === 'number' ? value.balance : Number(value.balance);
	const updatedAt = typeof value.updated_at === 'string' ? value.updated_at : '';
	return {
		id,
		name: isUnsetWalletName(rawName) ? defaultWalletName(index) : rawName,
		balance: Number.isFinite(balanceRaw) ? roundMoney(balanceRaw) : 0,
		updated_at: updatedAt
	};
}

export function normalizeExternalWallets(raw: unknown): ExternalWallet[] {
	if (Array.isArray(raw)) {
		if (raw.length === 0) return defaultExternalWallets();
		const seen = new Set<string>();
		return raw.map((item, index) => {
			const wallet = normalizeExternalWallet(item, index + 1);
			if (seen.has(wallet.id)) wallet.id = createWalletId();
			seen.add(wallet.id);
			return wallet;
		});
	}
	if (raw && typeof raw === 'object') {
		return [normalizeExternalWallet(raw, 1)];
	}
	return defaultExternalWallets();
}

export function walletsNeedPersist(raw: unknown, wallets: ExternalWallet[]): boolean {
	if (!Array.isArray(raw) || raw.length !== wallets.length) return true;
	return raw.some((item, index) => {
		if (!item || typeof item !== 'object' || Array.isArray(item)) return true;
		const value = item as Record<string, unknown>;
		return value.id !== wallets[index].id || value.name !== wallets[index].name;
	});
}

export function nextDefaultWalletName(wallets: ExternalWallet[]): string {
	let max = wallets.length;
	for (const wallet of wallets) {
		const match = /^Wallet #(\d+)$/.exec(wallet.name);
		if (match) max = Math.max(max, Number(match[1]));
	}
	return defaultWalletName(max + 1);
}

export function createExternalWallet(wallets: ExternalWallet[]): ExternalWallet {
	return {
		id: createWalletId(),
		name: nextDefaultWalletName(wallets),
		balance: 0,
		updated_at: ''
	};
}

export function totalWalletBalance(wallets: ExternalWallet[]): number {
	return roundMoney(wallets.reduce((sum, wallet) => sum + wallet.balance, 0));
}
