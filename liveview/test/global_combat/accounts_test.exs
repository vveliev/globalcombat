defmodule GlobalCombat.AccountsTest do
  use GlobalCombat.DataCase, async: true

  alias GlobalCombat.Accounts
  alias GlobalCombat.Accounts.{Account, AccountLogin}

  import GlobalCombat.AccountsFixtures

  describe "computer_account_id/0" do
    test "is the account the reserve_computer_account migration creates" do
      computer = GlobalCombat.Repo.get!(Accounts.Account, Accounts.computer_account_id())
      assert computer.name == Accounts.computer_name()
      assert Accounts.computer_account?(computer.id)
      refute Accounts.computer_account?(computer.id + 1)
    end
  end

  describe "register_account/1" do
    test "registers an account with a hashed password" do
      attrs = valid_account_attributes()
      assert {:ok, account} = Accounts.register_account(attrs)
      assert account.name == attrs["name"]
      assert account.email == attrs["email"]
      assert String.starts_with?(account.password, "pbkdf2-sha256$")
    end

    test "requires a matching password confirmation" do
      attrs = valid_account_attributes(%{"password_confirmation" => "somethingelse"})
      assert {:error, changeset} = Accounts.register_account(attrs)

      assert "the passwords you entered do not match" in errors_on(changeset).password_confirmation
    end

    test "requires at least five characters" do
      attrs = valid_account_attributes(%{"password" => "ab", "password_confirmation" => "ab"})
      assert {:error, changeset} = Accounts.register_account(attrs)
      assert "must be at least five letters" in errors_on(changeset).password
    end

    test "rejects a duplicate login name" do
      existing = account_fixture()
      attrs = valid_account_attributes(%{"name" => existing.name})
      assert {:error, changeset} = Accounts.register_account(attrs)
      assert "Login name already taken" in errors_on(changeset).name
    end

    test "rejects a duplicate email address" do
      existing = account_fixture()
      attrs = valid_account_attributes(%{"email" => existing.email})
      assert {:error, changeset} = Accounts.register_account(attrs)
      assert "There is already an account with that email address." in errors_on(changeset).email
    end
  end

  describe "authenticate_account/2" do
    test "succeeds for a modern (already-hashed) account with the right password" do
      account = account_fixture()

      assert {:ok, authenticated} =
               Accounts.authenticate_account(account.name, valid_account_password())

      assert authenticated.id == account.id
    end

    test "also accepts login by email address" do
      account = account_fixture()
      assert {:ok, _} = Accounts.authenticate_account(account.email, valid_account_password())
    end

    test "rejects the wrong password" do
      account = account_fixture()

      assert {:error, :bad_password} =
               Accounts.authenticate_account(account.name, "wrongpassword")
    end

    test "rejects an unknown login" do
      assert {:error, :not_found} = Accounts.authenticate_account("nobody-here", "whatever1")
    end

    test "rejects a disabled account, even with the correct password" do
      account = legacy_plaintext_account_fixture()
      disable_account!(account)
      assert {:error, :disabled} = Accounts.authenticate_account(account.name, account.password)
    end

    test "accepts a legacy plaintext row and rehashes it to PBKDF2 on success" do
      account = legacy_plaintext_account_fixture(password: "plaintextpw")

      assert {:ok, authenticated} = Accounts.authenticate_account(account.name, "plaintextpw")
      assert String.starts_with?(authenticated.password, "pbkdf2-sha256$")

      # and the account can still log in afterwards, now via the PBKDF2 branch
      assert {:ok, _} = Accounts.authenticate_account(account.name, "plaintextpw")
    end

    test "accepts a legacy truncated SHA-512 hash and rehashes it to PBKDF2 on success" do
      account = legacy_hashed_account_fixture(password: "oldhashedpw")

      assert {:ok, authenticated} = Accounts.authenticate_account(account.name, "oldhashedpw")
      assert String.starts_with?(authenticated.password, "pbkdf2-sha256$")

      assert {:ok, _} = Accounts.authenticate_account(account.name, "oldhashedpw")
    end

    test "rejects the wrong password against a legacy plaintext row" do
      account = legacy_plaintext_account_fixture(password: "plaintextpw")

      assert {:error, :bad_password} =
               Accounts.authenticate_account(account.name, "wrongpassword")
    end

    test "rejects the stored PBKDF2 hash typed back in as the password, and keeps the row" do
      account = account_fixture()

      assert {:error, :bad_password} =
               Accounts.authenticate_account(account.name, account.password)

      assert Repo.get!(Account, account.id).password == account.password
      assert {:ok, _} = Accounts.authenticate_account(account.name, valid_account_password())
    end

    test "rejects a stored legacy hash typed back in as the password" do
      account = legacy_hashed_account_fixture(password: "oldhashedpw")
      stored = Repo.get!(Account, account.id).password

      assert {:error, :bad_password} = Accounts.authenticate_account(account.name, stored)
      assert {:ok, _} = Accounts.authenticate_account(account.name, "oldhashedpw")
    end

    test "the reserved Computer account never logs in, even with its stored password" do
      computer = Repo.get!(Account, Accounts.computer_account_id())

      assert {:error, :not_found} =
               Accounts.authenticate_account(computer.name, computer.password)

      assert Repo.get!(Account, computer.id).password == computer.password
    end
  end

  describe "record_login/2" do
    test "bumps num_logins, sets last_on, and writes an account_login row" do
      account = account_fixture()
      assert account.num_logins == 0

      assert {:ok, updated} =
               Accounts.record_login(account,
                 ip_address: "203.0.113.5",
                 user_agent: "TestAgent/1.0"
               )

      assert updated.num_logins == 1
      assert updated.last_on

      login = Repo.get_by!(AccountLogin, account_id: account.id)
      assert login.ipaddress == "203.0.113.5"
      assert login.browser == "TestAgent/1.0"
      refute login.adminused
    end

    test "does not blow up when called twice in the same second (insert ignore semantics)" do
      account = account_fixture()

      assert {:ok, _} = Accounts.record_login(account, ip_address: "203.0.113.5")
      assert {:ok, _} = Accounts.record_login(account, ip_address: "203.0.113.5")
    end
  end

  describe "login names with @" do
    test "registration rejects them" do
      attrs = valid_account_attributes(%{"name" => "victim@mail.com"})
      assert {:error, changeset} = Accounts.register_account(attrs)
      assert "cannot contain @ or spaces" in errors_on(changeset).name
    end

    test "lookup does not raise when a legacy name equals another account's email" do
      victim = account_fixture()

      squatter =
        Repo.insert!(%Accounts.Account{
          name: victim.email,
          email: unique_account_email(),
          password: "x"
        })

      assert Accounts.get_account_by_login(victim.email).id == squatter.id
      assert Accounts.get_account_by_login(victim.name).id == victim.id
    end
  end

  describe "password reset by token" do
    test "requesting a reset does not change the password" do
      account = account_fixture()

      assert {:ok, _, token} = Accounts.request_password_reset(account.name)
      assert byte_size(token) >= 43
      assert {:ok, _} = Accounts.authenticate_account(account.name, valid_account_password())

      stored = Repo.reload!(account)
      refute stored.reset_token_hash == token
      assert stored.reset_token_hash == Base.encode16(:crypto.hash(:sha256, token), case: :lower)
    end

    test "unknown login yields :error" do
      assert :error = Accounts.request_password_reset("nobody-here")
    end

    test "the reserved Computer account cannot request a reset" do
      assert :error = Accounts.request_password_reset(Accounts.computer_name())
    end

    test "the token sets a new password exactly once" do
      account = account_fixture()
      {:ok, _, token} = Accounts.request_password_reset(account.email)

      assert {:ok, _} = Accounts.reset_password_with_token(token, "brandnewpw")
      assert {:ok, _} = Accounts.authenticate_account(account.name, "brandnewpw")
      assert {:error, :invalid_token} = Accounts.reset_password_with_token(token, "another-pw")
    end

    test "a weak password is rejected and the token survives" do
      account = account_fixture()
      {:ok, _, token} = Accounts.request_password_reset(account.name)

      assert {:error, %Ecto.Changeset{}} = Accounts.reset_password_with_token(token, "ab")
      assert Accounts.get_account_by_reset_token(token)
    end

    test "an expired token is rejected" do
      account = account_fixture()
      {:ok, _, token} = Accounts.request_password_reset(account.name)

      account
      |> Repo.reload!()
      |> Ecto.Changeset.change(
        reset_token_expires_at: DateTime.add(DateTime.utc_now(:second), -1)
      )
      |> Repo.update!()

      assert {:error, :invalid_token} = Accounts.reset_password_with_token(token, "brandnewpw")
    end
  end

  describe "change_password/3" do
    test "changes the password when the old password is correct" do
      account = account_fixture()

      assert {:ok, updated} =
               Accounts.change_password(account, valid_account_password(), "newpassword1")

      assert {:ok, _} = Accounts.authenticate_account(account.name, "newpassword1")
      assert updated.password != account.password
    end

    test "rejects the wrong old password" do
      account = account_fixture()

      assert {:error, :bad_old_password} =
               Accounts.change_password(account, "wrongoldpassword", "newpassword1")

      assert {:ok, _} = Accounts.authenticate_account(account.name, valid_account_password())
    end

    test "works against a legacy plaintext row's old password too" do
      account = legacy_plaintext_account_fixture(password: "plaintextpw")

      assert {:ok, _updated} = Accounts.change_password(account, "plaintextpw", "newpassword1")
      assert {:ok, _} = Accounts.authenticate_account(account.name, "newpassword1")
    end

    test "does not accept the stored hash as the current password" do
      account = account_fixture()

      assert {:error, :bad_old_password} =
               Accounts.change_password(account, account.password, "newpassword1")
    end
  end
end
