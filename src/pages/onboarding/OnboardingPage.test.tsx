import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { RunoutApi } from '../../data/api';
import { connectedApi, fakeAuthApi, fakeSourcesApi, makeSession, makeSources } from '../../test/fixtures';
import { location, renderApp } from '../../test/renderApp';

function supportPasskeys() {
  Object.defineProperty(globalThis, 'PublicKeyCredential', {
    configurable: true,
    value: { parseCreationOptionsFromJSON: () => ({}), parseRequestOptionsFromJSON: () => ({}) },
  });
}

/** An invited account: signed in, no passkey, no codes, no Last.fm, nothing stored. */
function invitedApi(): RunoutApi & { auth: ReturnType<typeof fakeAuthApi> } {
  const auth = fakeAuthApi({ session: makeSession({ user: { displayName: 'Dana', timezone: 'America/Los_Angeles' }, methods: { passkeys: 0, recoveryCodes: 0, lastfm: false }, providers: [{ id: 'spotify', available: true, reason: null }] }), passkeys: [] });
  return { ...connectedApi(), getConnection: async () => ({ status: 'none', displayName: 'Dana', timezone: 'America/Los_Angeles', features: [] }), auth };
}

beforeEach(() => {
  localStorage.clear();
  supportPasskeys();
});
afterEach(() => {
  delete (globalThis as { PublicKeyCredential?: unknown }).PublicKeyCredential;
});

describe('Onboarding', () => {
  it('sends an invited account without a passkey to /welcome from any page', async () => {
    renderApp(invitedApi(), '/overview?period=all');
    expect(await screen.findByRole('heading', { name: 'Welcome to Runout, Dana.' }, { timeout: 5000 })).toBeInTheDocument();
    await waitFor(() => expect(location.current).toMatch(/^\/welcome/));
  });

  it('walks through passkey, recovery codes and a source, then opens the Overview', async () => {
    const user = userEvent.setup();
    const api = invitedApi();
    renderApp(api, '/welcome');
    await screen.findByRole('heading', { name: 'Welcome to Runout, Dana.' });
    const steps = screen.getByRole('list', { name: 'Steps' });
    expect(within(steps).getByText('Passkey').closest('li')).toHaveAttribute('aria-current', 'step');

    await user.type(screen.getByRole('textbox', { name: 'Passkey name' }), 'Phone');
    await user.click(screen.getByRole('button', { name: 'Add a passkey' }));
    expect(api.auth.calls).toContain('addPasskey:Phone');
    const codes = await screen.findByRole('list', { name: 'Your recovery codes' });
    expect(within(codes).getAllByRole('listitem')).toHaveLength(10);
    expect(within(steps).getByText('Recovery codes').closest('li')).toHaveAttribute('aria-current', 'step');

    await user.click(screen.getByRole('button', { name: 'I saved them' }));
    expect(screen.getByRole('link', { name: 'Connect Spotify' })).toHaveAttribute('href', '/api/auth/spotify');
    expect(screen.queryByRole('region', { name: 'History' })).not.toBeInTheDocument();
    expect(await screen.findByLabelText('ListenBrainz user token')).toHaveAttribute('type', 'password');
    const disclosure = screen.getByRole('list', { name: 'What to know in this beta' });
    expect(disclosure).toHaveTextContent('Spotify may miss plays');
    expect(disclosure).toHaveTextContent('server operator can read your listening history');
    expect(disclosure).toHaveTextContent('Deleting your account removes all its data');
    expect(disclosure).toHaveTextContent('Backups, if the server operator keeps any');
    await user.click(screen.getByRole('button', { name: 'Skip for now' }));
    await waitFor(() => expect(location.current).toMatch(/^\/overview/));
  });

  it.each([
    { listenbrainz: true, spotify: false, text: 'ListenBrainz' },
    { listenbrainz: false, spotify: true, text: 'Spotify' },
    { listenbrainz: true, spotify: true, text: 'ListenBrainz or Spotify' },
  ])('offers an optional Settings link for $text history', async ({ listenbrainz, spotify }) => {
    const user = userEvent.setup();
    const api = invitedApi();
    api.auth = fakeAuthApi({ session: makeSession({
      methods: { passkeys: 1, recoveryCodes: 10, lastfm: false },
      providers: [
        { id: 'listenbrainz_import', available: listenbrainz, reason: listenbrainz ? null : 'disabled' },
        { id: 'spotify_history', available: spotify, reason: spotify ? null : 'disabled' },
      ],
    }) });
    renderApp(api, '/welcome');
    const block = await screen.findByRole('region', { name: 'History' });
    expect(within(block).getByRole('link', { name: 'Import history' })).toHaveAttribute('href', '/settings?period=all#sources');
    await user.click(screen.getByRole('button', { name: 'Skip for now' }));
    await waitFor(() => expect(location.current).toMatch(/^\/overview/));
  });

  it('connects ListenBrainz on the welcome page with a token, for someone with no Spotify and no plays', async () => {
    const user = userEvent.setup();
    const api = invitedApi();
    api.auth = fakeAuthApi({ session: makeSession({ user: { displayName: 'Dana', timezone: 'America/Los_Angeles' }, methods: { passkeys: 1, recoveryCodes: 10, lastfm: false } }), passkeys: [] });
    const sources = fakeSourcesApi();
    renderApp({ ...api, sources }, '/welcome');
    await screen.findByRole('heading', { name: 'Welcome to Runout, Dana.' });
    await screen.findByRole('list', { name: 'What to know in this beta' });
    await user.type(await screen.findByLabelText('ListenBrainz user token'), 'lb-token');
    expect(screen.getByText(/ListenBrainz history is public/)).toBeInTheDocument();
    await user.click(screen.getByLabelText('I understand'));
    await user.click(screen.getByRole('button', { name: 'Connect ListenBrainz' }));
    expect(sources.calls).toContain('connectListenbrainz:lb-token');
    expect(sources.calls).toContain('listenbrainzAcknowledged:true');
    expect(await screen.findByRole('status')).toHaveTextContent('ListenBrainz is connected as dana_lb');
    expect(screen.queryByLabelText('ListenBrainz user token')).not.toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: 'Open your Overview' }));
    await waitFor(() => expect(location.current).toMatch(/^\/overview/));
  });

  it('leaves the owner alone: Last.fm accounts are never sent to /welcome', async () => {
    renderApp(connectedApi(), '/overview?period=all');
    expect(await screen.findByText('4,321')).toBeInTheDocument();
    expect(location.current).toMatch(/^\/overview/);
  });

  it('hides Spotify in hosted mode', async () => {
    const api = invitedApi();
    api.auth = fakeAuthApi({ session: makeSession({
      user: { displayName: 'Dana', timezone: 'America/Los_Angeles' },
      methods: { passkeys: 1, recoveryCodes: 10, lastfm: false },
      providers: [{ id: 'spotify', available: false, reason: 'hosted_mode' }],
    }) });
    renderApp(api, '/welcome');
    await screen.findByRole('heading', { name: 'Welcome to Runout, Dana.' });
    expect(screen.queryByRole('link', { name: 'Connect Spotify' })).not.toBeInTheDocument();
  });

  it.each([
    { available: true, reason: null, connect: true },
    { available: false, reason: 'disabled', connect: false },
  ])('offers Spotify only when available: $reason', async ({ available, reason, connect }) => {
    const api = invitedApi();
    api.auth = fakeAuthApi({ session: makeSession({
      methods: { passkeys: 1, recoveryCodes: 10, lastfm: false },
      providers: [{ id: 'spotify', available, reason }],
    }) });
    renderApp(api, '/welcome');
    await screen.findByRole('heading', { name: /Welcome to Runout/ });
    expect(screen.queryByRole('link', { name: 'Connect Spotify' }) !== null).toBe(connect);
  });

  it('shows setup help in order and copies only the server redirect URI', async () => {
    const user = userEvent.setup();
    const writeText = vi.spyOn(navigator.clipboard, 'writeText');
    const api = invitedApi();
    api.auth = fakeAuthApi({ session: makeSession({
      methods: { passkeys: 1, recoveryCodes: 10, lastfm: false },
      providers: [{ id: 'spotify', available: false, reason: 'not_configured' }],
    }) });
    api.sources = fakeSourcesApi(makeSources({ configured: false, redirectUri: 'https://example.test/api/auth/spotify/callback' }));
    renderApp(api, '/welcome');
    expect(await screen.findByText('Not set up')).toBeInTheDocument();
    expect(screen.getByRole('region', { name: 'Spotify' })).toHaveTextContent('Not set up');
    await user.click(screen.getByRole('button', { name: 'Set up' }));
    const help = screen.getByRole('dialog', { name: 'Set up Spotify' });
    expect(within(help).getByRole('heading', { name: 'Set up Spotify' })).toHaveFocus();
    const steps = within(help).getAllByRole('listitem').map((step) => step.textContent);
    expect(within(help).getByRole('list').tagName).toBe('OL');
    expect(steps[0]).toMatch(/^Sign up as a Spotify developer/);
    expect(steps[1]).toMatch(/^Create an app/);
    expect(steps[2]).toContain('https://example.test/api/auth/spotify/callback');
    expect(steps[3]).toContain('SPOTIFY_CLIENT_SECRET');
    expect(steps[4]).toContain('Restart Runout');
    await user.click(within(help).getByRole('button', { name: 'Copy Spotify redirect URI' }));
    expect(writeText).toHaveBeenCalledWith('https://example.test/api/auth/spotify/callback');
    expect(await within(help).findByRole('button', { name: 'Copy Spotify redirect URI' })).toHaveTextContent('Copied');
  });

  it.each([
    { clipboard: 'fails' },
    { clipboard: 'missing' },
  ])('leaves the redirect selectable when clipboard $clipboard', async ({ clipboard }) => {
    const user = userEvent.setup();
    const original = Object.getOwnPropertyDescriptor(navigator, 'clipboard');
    if (clipboard === 'fails') {
      vi.spyOn(navigator.clipboard, 'writeText').mockRejectedValueOnce(new Error('denied'));
    } else {
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: undefined });
    }
    const api = invitedApi();
    api.auth = fakeAuthApi({ session: makeSession({
      methods: { passkeys: 1, recoveryCodes: 10, lastfm: false },
      providers: [{ id: 'spotify', available: false, reason: 'not_configured' }],
    }) });
    api.sources = fakeSourcesApi(makeSources({ configured: false, redirectUri: 'https://example.test/callback' }));
    renderApp(api, '/welcome');
    await user.click(await screen.findByRole('button', { name: 'Set up' }));
    const help = screen.getByRole('dialog', { name: 'Set up Spotify' });
    await user.click(within(help).getByRole('button', { name: 'Copy Spotify redirect URI' }));
    expect(await within(help).findByRole('status')).toHaveTextContent('Select and copy');
    expect(within(help).getByText('https://example.test/callback')).toBeInTheDocument();
    expect(within(help).getByRole('button', { name: 'Copy Spotify redirect URI' })).toHaveTextContent('Copy');
    if (original) Object.defineProperty(navigator, 'clipboard', original);
  });
});
