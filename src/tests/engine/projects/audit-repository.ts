import { UserRepository } from "./user-repository";
class AuditRepository {
  constructor(private repo: UserRepository) {}
  audit() {
    this.repo.find(2);
  }
}
