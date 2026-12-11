import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '../../data/api';
import { createPasskey } from '../../lib/webauthn';
import { connectedApi, fakeAuthApi, makeSession } from '../../test/fixtures';
import { location, renderApp } from '../../test/renderApp';

afterEach(() => {
  vi.restoreAllMocks();
  delete (globalThis as { PublicKeyCredential?: unknown }).PublicKeyCredential;
});

describe('Invitation link acceptance', () => {
  it('posts only after the button is clicked and removes the token from the route', async () => {
    const user = userEvent.setup();
    const auth = fakeAuthApi({ session: { signedIn: false } });
    const accept = vi.fn(auth.acceptInvitation);
    auth.acceptInvitation = accept;
    renderApp({ ...connectedApi(), getConnection: async () => ({ status: 'signed_out' }), auth }, '/welcome/accept?token=private-token');
    await screen.findByRole('heading', { name: 'You’ve been invited to Runout' });
    expect(accept).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Accept invitation' }));
    await waitFor(() => expect(accept).toHaveBeenCalledWith('private-token'));
    await waitFor(() => expect(location.current).toMatch(/^\/welcome/));
  });

  it('explains an invalid or already used link', async () => {
    const user = userEvent.setup();
    const auth = fakeAuthApi({ session: { signedIn: false } });
    auth.acceptInvitation = async () => { throw new ApiError(422, 'invalid', 'link_invalid'); };
    renderApp({ ...connectedApi(), getConnection: async () => ({ status: 'signed_out' }), auth }, '/welcome/accept?token=old');
    await user.click(await screen.findByRole('button', { name: 'Accept invitation' }));
    expect(await screen.findByRole('alert')).toHaveTextContent('expired or was already used');
  });
});

describe('Invitation-code registration', () => {
  it('clears the setup fragment and keeps recovery codes visible after the new session loads', async () => {
    const user = userEvent.setup();
    const auth = fakeAuthApi({ session: { signedIn: false } });
    const join = vi.fn(async () => {
      auth.status = async () => makeSession();
      return { session: makeSession(), recoveryCodes: ['one-11111'] };
    });
    auth.join = join;
    renderApp({ ...connectedApi(), getConnection: async () => ({ status: 'signed_out' }), auth }, '/join#setup=ABCD-EFGH-JKMN-PQRS');

    await waitFor(() => expect(location.current).toBe('/join'));
    expect(screen.queryByLabelText('Invitation code')).not.toBeInTheDocument();
    await user.type(screen.getByLabelText('Display name'), 'Dana');
    await user.click(screen.getByRole('button', { name: 'Create account with a passkey' }));
    expect(join).toHaveBeenCalledWith(expect.objectContaining({ code: 'ABCDEFGHJKMNPQRS', displayName: 'Dana' }));
    expect(await screen.findByRole('region', { name: 'Your recovery codes' })).toHaveTextContent('one-11111');
    expect(screen.queryByText(/already signed in/)).not.toBeInTheDocument();
  });

  it('creates a passkey, shows recovery codes, then continues to welcome', async () => {
    class Credential {
      static parseCreationOptionsFromJSON() { return {}; }
      static parseRequestOptionsFromJSON() { return {}; }
      toJSON() { return { id: 'credential' }; }
    }
    Object.defineProperty(globalThis, 'PublicKeyCredential', { configurable: true, value: Credential });
    Object.defineProperty(navigator, 'credentials', { configurable: true, value: { create: vi.fn(async () => new Credential()) } });
    const auth = fakeAuthApi({ session: { signedIn: false } });
    auth.join = async () => {
      await createPasskey({} as PublicKeyCredentialCreationOptionsJSON);
      return { session: makeSession(), recoveryCodes: ['one-11111', 'two-22222'] };
    };
    const user = userEvent.setup();
    renderApp({ ...connectedApi(), getConnection: async () => ({ status: 'signed_out' }), auth }, '/join');
    await user.type(screen.getByLabelText('Invitation code'), 'abcd-efgh-ijkl-mnop');
    await user.type(screen.getByLabelText('Display name'), 'Dana');
    await user.click(screen.getByRole('button', { name: 'Create account with a passkey' }));
    expect(await screen.findByRole('region', { name: 'Your recovery codes' })).toHaveTextContent('one-11111');
    await user.click(screen.getByRole('button', { name: 'I saved them' }));
    await waitFor(() => expect(location.current).toMatch(/^\/welcome/));
  });

  it.each([
    ['invite_invalid', 'That code isn’t valid'],
    ['invalid_profile', 'Check your display name and timezone'],
    ['challenge_expired', 'That took too long'],
    ['passkey_rejected', 'That passkey wasn’t accepted'],
    ['rate_limited', 'Too many attempts'],
  ])('shows the %s error and keeps the form', async (code, message) => {
    const auth = fakeAuthApi({ session: { signedIn: false } });
    auth.join = async () => { throw new ApiError(422, 'failed', code); };
    const user = userEvent.setup();
    renderApp({ ...connectedApi(), getConnection: async () => ({ status: 'signed_out' }), auth }, '/join');
    await user.type(screen.getByLabelText('Invitation code'), 'bad-code');
    await user.type(screen.getByLabelText('Display name'), 'Dana');
    await user.click(screen.getByRole('button', { name: 'Create account with a passkey' }));
    expect(await screen.findByRole('alert')).toHaveTextContent(message);
    expect(screen.getByLabelText('Display name')).toHaveValue('Dana');
  });

  it('directs an already signed-in visitor to the overview', async () => {
    const auth = fakeAuthApi({ session: makeSession() });
    renderApp({ ...connectedApi(), auth }, '/join');
    expect(await screen.findByText(/already signed in/)).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'Go to your Overview' })).toHaveAttribute('href', '/overview');
  });
});
