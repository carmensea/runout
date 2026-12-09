import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it } from 'vitest';
import type { AdminApi } from '../../data/api';
import { ApiError } from '../../data/api';
import type { AdminAccount, Invitation } from '../../data/types';
import { connectedApi, fakeAuthApi, makeSession } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

function account(overrides: Partial<AdminAccount> = {}): AdminAccount {
  return { id: '6f1c2b9e-1d2a-4c3b-9e8f-0a1b2c3d4e5f', displayName: 'Dana', role: 'admin', features: ['memories'], createdAt: '2026-12-01T12:00:00Z', lastActiveAt: '2026-12-07T12:00:00Z', passkeys: 2, recoveryCodesLeft: 8, invitedBy: 'Owner', ...overrides };
}

function invitation(overrides: Partial<Invitation> = {}): Invitation {
  return { id: 1, note: 'For Dana', createdAt: '2026-12-01T12:00:00Z', expiresAt: '2026-12-14T12:00:00Z', status: 'active', redeemedBy: null, createdBy: 'Owner', ...overrides };
}

function fakeAdmin(overrides: Partial<AdminApi> = {}): AdminApi & { calls: string[] } {
  const calls: string[] = [];
  let accounts = [account()];
  let invitations = [invitation()];
  return {
    calls,
    accounts: async () => accounts,
    setRole: async (id, role) => {
      calls.push(`role:${id}:${role}`);
      accounts = accounts.map((item) => item.id === id ? { ...item, role } : item);
      return accounts[0]!;
    },
    setFeature: async (id, feature, enabled) => {
      calls.push(`feature:${id}:${feature}:${enabled}`);
      accounts = accounts.map((item) => item.id === id ? { ...item, features: enabled ? [...item.features, feature] : item.features.filter((value) => value !== feature) } : item);
      return accounts[0]!;
    },
    invitations: async () => invitations,
    createInvitation: async (note, days) => {
      calls.push(`invite:${note}:${days}`);
      const created = invitation({ id: 2, note });
      invitations = [created, ...invitations];
      return { invitation: created, code: 'ABCD-EFGH-IJKL-MNOP' };
    },
    revokeInvitation: async (id) => {
      calls.push(`revoke:${id}`);
      invitations = invitations.map((item) => item.id === id ? { ...item, status: 'revoked' } : item);
    },
    ...overrides,
  };
}

function adminApi(admin: AdminApi, operator = false) {
  const base = connectedApi();
  return {
    ...base,
    getConnection: async () => ({ ...await base.getConnection(), ...(operator ? { operator: { expiresAt: '2026-12-08T12:00:00Z' } } : {}) }),
    auth: fakeAuthApi({ session: makeSession({ user: { displayName: 'Owner', timezone: 'Europe/London', admin: true } }) }),
    admin,
  };
}

describe('Settings administration', () => {
  it('is hidden for members and shown for admins', async () => {
    const member = connectedApi();
    member.auth = fakeAuthApi({ session: makeSession({ user: { displayName: 'Dana', timezone: 'Europe/London', admin: false } }) });
    const view = renderApp(member, '/settings');
    expect(await screen.findByRole('tab', { name: 'Account' })).toBeInTheDocument();
    expect(screen.queryByRole('tab', { name: 'Administration' })).not.toBeInTheDocument();
    view.unmount();
    renderApp(adminApi(fakeAdmin()), '/settings#administration');
    expect(await screen.findByRole('heading', { name: 'Administration' })).toBeInTheDocument();
    expect(await screen.findByText('Dana')).toBeInTheDocument();
  });

  it('confirms role changes and explains the last-admin conflict', async () => {
    const user = userEvent.setup();
    const admin = fakeAdmin();
    renderApp(adminApi(admin), '/settings#administration');
    await user.click(await screen.findByRole('button', { name: 'Admin' }));
    const confirm = screen.getByRole('group', { name: 'Confirm role change' });
    await user.click(within(confirm).getByRole('button', { name: 'Confirm' }));
    await waitFor(() => expect(admin.calls).toContain('role:6f1c2b9e-1d2a-4c3b-9e8f-0a1b2c3d4e5f:member'));

    const blocked = fakeAdmin({ setRole: async () => { throw new ApiError(409, 'last', 'last_admin'); } });
    renderApp(adminApi(blocked), '/settings#administration');
    const buttons = await screen.findAllByRole('button', { name: 'Admin' });
    await user.click(buttons.at(-1)!);
    const groups = screen.getAllByRole('group', { name: 'Confirm role change' });
    await user.click(within(groups.at(-1)!).getByRole('button', { name: 'Confirm' }));
    expect(await screen.findByText('Grant admin to another account first.')).toBeInTheDocument();
  });

  it('changes a feature and creates and revokes an invitation', async () => {
    const user = userEvent.setup();
    const admin = fakeAdmin();
    renderApp(adminApi(admin), '/settings#administration');
    await user.click(await screen.findByRole('checkbox', { name: 'Last.fm sync' }));
    await waitFor(() => expect(admin.calls).toContain('feature:6f1c2b9e-1d2a-4c3b-9e8f-0a1b2c3d4e5f:lastfm_sync:true'));
    await user.type(screen.getByLabelText('Private note (optional)'), 'Beta friend');
    await user.click(screen.getByRole('button', { name: 'Create invitation' }));
    expect(await screen.findByText('ABCD-EFGH-IJKL-MNOP')).toBeInTheDocument();
    expect(screen.getByText('This code is shown only now. Share it privately.')).toBeInTheDocument();
    const revokeButtons = await screen.findAllByRole('button', { name: 'Revoke' });
    await user.click(revokeButtons[0]!);
    const confirm = screen.getByRole('group', { name: 'Confirm invitation revoke' });
    await user.click(within(confirm).getByRole('button', { name: 'Revoke' }));
    await waitFor(() => expect(admin.calls).toContain('revoke:2'));
  });

  it('shows operator read-only notice and disables administration controls', async () => {
    renderApp(adminApi(fakeAdmin(), true), '/settings#administration');
    expect(await screen.findByText(/Operator view: these settings/)).toBeInTheDocument();
    expect(await screen.findByRole('button', { name: 'Admin' })).toBeDisabled();
    expect(screen.getByRole('button', { name: 'Create invitation' })).toBeDisabled();
  });
});
